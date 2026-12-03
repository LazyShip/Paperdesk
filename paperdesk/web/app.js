'use strict';

const byId = (id) => document.getElementById(id);
const results = byId('results');
const search = byId('search');
const tagFilter = byId('tag');
const form = byId('metadata');
const fileInput = byId('files');
const deleteDialog = byId('delete-dialog');
const deleteCancel = byId('cancel-delete');
const deleteConfirm = byId('confirm-delete');
const retranslateDialog = byId('retranslate-dialog');
const retranslateCancel = byId('cancel-retranslate');
const retranslateConfirm = byId('confirm-retranslate');
const formulaDialog = byId('formula-dialog');
const formulaPreview = byId('formula-preview');
const formulaStatus = byId('formula-status');
const formulaMarker = '[[PAPERDESK_PDF_FORMULA]]';
let formulaTrigger = null;
const layoutTextDialog = byId('layout-text-dialog');
const layoutTextContent = byId('layout-text-content');
let layoutTextTrigger = null;
const phases = {
  extract_wait: '等待提取', extracting: '正在提取', ready: '已整理',
  extract_failed: '提取失败', translate_wait: '等待翻译', translating: '正在翻译',
  translate_failed: '翻译暂停', translated: '翻译完成',
};
let config = {enabled: false, limit_mb: 40};
let paper = null;
let selected = '';
let position = 0;
let mode = 'source';
const selectedReaderModes = new Map();
let pageSizes = [];
const defaultBodyFontPt = 10.5;
let pagePoints = [];
let bodyFontPt = defaultBodyFontPt;
let layoutFailed = false;
let layoutVersion = 0;
const readerPages = [];
const readerBody = byId('reader-content');
const wideReader = matchMedia('(min-width: 731px)');
const sourceColumn = document.createElement('div');
const translationColumn = document.createElement('div');
sourceColumn.id = 'reader-source-column';
translationColumn.id = 'reader-translation-column';
for (const [column, label] of [[sourceColumn, '原版 PDF'], [translationColumn, '译文']]) {
  column.className = 'reader-column';
  column.tabIndex = 0;
  column.setAttribute('role', 'region');
  column.setAttribute('aria-label', label);
}
let splitReader = false;
let activeColumn = sourceColumn;
let syncFrame;
const mirroredScroll = new WeakMap();
let copyFeedback;
const previewObserver = 'IntersectionObserver' in window ? new IntersectionObserver((entries) => {
  for (const entry of entries) {
    if (!entry.isIntersecting) continue;
    previewObserver.unobserve(entry.target);
    const image = entry.target.querySelector('img');
    image.src = image.dataset.src;
  }
}, {rootMargin: '500px 0px'}) : null;
const visibleLayouts = new WeakMap();
const layoutSizeObserver = 'ResizeObserver' in window ? new ResizeObserver((entries) => {
  for (const {target} of entries) fitLayoutText(visibleLayouts.get(target));
}) : null;
let listVersion = '';
let refreshRequest = null;
let searchDelay;
let uploading = false;
let modifying = false;
let leaving = false;

function element(name, content, className) {
  const node = document.createElement(name);
  if (content) node.textContent = content;
  if (className) node.className = className;
  return node;
}

async function api(path, options = {}) {
  const response = await fetch(path, {...options, headers: {'X-Paperdesk': '1', ...options.headers}});
  if (response.status === 401) {
    goToLogin(true);
    throw new Error('请重新登录。');
  }
  const data = await response.json();
  if (!response.ok) throw new Error(data.error || '请求失败，请重试。');
  return data;
}

function goToLogin(keepPaper = false) {
  if (leaving) return;
  leaving = true;
  location.replace('/login' + (keepPaper ? location.hash : ''));
}

function notify(message = '') {
  const notice = byId('notice');
  notice.hidden = !message;
  if (notice.textContent !== message) notice.textContent = message;
}

function stateText(item) {
  if (item.phase === 'ready' && !item.total) return '无可读正文';
  const label = phases[item.phase] || '处理中';
  return item.phase === 'translating' ? `${label} ${item.done}/${item.total}` : label;
}

function translatedTitle(item) {
  const title = (item.title_zh || '').trim();
  return title === item.title.trim() ? '' : title;
}

function renderConfig() {
  const status = byId('api-status');
  status.classList.toggle('active', config.enabled);
  const label = config.enabled ? `${config.auto ? '自动翻译' : '手动翻译'} · ${config.language}` :
    (config.error ? '翻译配置有误' : '翻译未启用');
  if (status.textContent !== label) status.textContent = label;
  status.title = config.error || '';
}

function renderList(data) {
  const signature = JSON.stringify(data) + position + search.value + tagFilter.value;
  if (signature === listVersion) return;
  listVersion = signature;
  const currentTag = tagFilter.value;
  tagFilter.replaceChildren(new Option('全部标签', ''), ...data.tags.map((item) => new Option(item, item)));
  tagFilter.value = data.tags.includes(currentTag) ? currentTag : '';
  if (currentTag && !tagFilter.value) {
    position = 0;
    refresh();
    return;
  }
  const rows = data.papers.map((item) => {
    const row = element('button', '', 'article');
    row.type = 'button';
    row.append(element('span', item.title, 'title'), element('span', stateText(item),
      item.phase.endsWith('failed') ? 'status problem' : 'status'));
    const subtitle = translatedTitle(item);
    if (subtitle) row.append(element('span', subtitle, 'translated-title'));
    if (item.tags.length) {
      const tags = element('span', '', 'tags');
      tags.append(...item.tags.map((tag) => element('span', tag, 'tag')));
      row.append(tags);
    }
    row.addEventListener('click', () => { location.hash = `文献-${item.id}`; });
    return row;
  });
  if (rows.length) results.replaceChildren(...rows);
  else results.replaceChildren(element('div', search.value || currentTag ? '没有符合条件的文献。' : '上传第一份 PDF，开始建立文献库。', 'empty'));
  byId('pager').hidden = !position && !data.more;
  byId('prev').disabled = position === 0;
  byId('next').disabled = !data.more;
  byId('page-number').textContent = `第 ${position / 40 + 1} 页`;
}

function hasLegacyBody(item) {
  const currentVersion = config.translation_body_version ?? 1;
  return Number.isInteger(item?.body_filter_version) && item.body_filter_version < currentVersion && item.done > 0;
}

function needsBodyRetranslation(item) {
  return hasLegacyBody(item) && ['translated', 'translate_failed'].includes(item.phase);
}

function renderPaper() {
  if (!paper) return;
  byId('paper-filename').textContent = paper.filename;
  byId('paper-title').textContent = paper.title;
  const subtitle = byId('paper-title-zh');
  subtitle.textContent = translatedTitle(paper);
  subtitle.hidden = !subtitle.textContent;
  const doi = byId('paper-doi');
  doi.textContent = paper.doi ? `DOI ${paper.doi}` : '';
  doi.hidden = !paper.doi;
  byId('paper-tags').replaceChildren(...paper.tags.map((tag) => element('span', tag, 'tag')));
  const status = [stateText(paper), paper.language, paper.error,
    paper.blank_pages.length && paper.total ? '部分页面未提取到文字' : ''].filter(Boolean).join(' · ');
  if (byId('paper-state').textContent !== status) byId('paper-state').textContent = status;
  const path = `/api/papers/${paper.id}`;
  byId('download-pdf').href = `${path}/pdf`;
  byId('download-translation').href = `${path}/translation`;
  const retainedExport = paper.retranslate_body_pending && hasLegacyBody(paper) && paper.done === paper.total;
  byId('download-translation').hidden = paper.phase !== 'translated' && !retainedExport;
  byId('retry').hidden = paper.phase !== 'extract_failed';
  byId('identify-title').hidden = ['extract_wait', 'extracting'].includes(paper.phase);
  const legacyTranslation = needsBodyRetranslation(paper);
  const retranslate = byId('retranslate-body');
  retranslate.hidden = !config.enabled || !legacyTranslation;
  retranslate.textContent = config.translation_body_version >= 3 ? '生成版面译文…' : '重新翻译正文…';
  const translate = byId('translate');
  translate.hidden = !config.enabled || legacyTranslation || !paper.total || !['ready', 'translate_failed', 'translated'].includes(paper.phase) ||
    (paper.phase === 'translated' && paper.language === config.language);
  translate.textContent = paper.language && paper.language !== config.language ? `改译为${config.language}` :
    (paper.phase === 'translate_failed' ? '继续翻译' : '开始翻译');
  renderReader();
}

function buildPDFPreview(number, onLoad, onError) {
  const source = element('figure', '', 'pdf-sheet');
  const image = element('img', '', 'pdf-image');
  image.alt = `原版 PDF 第 ${number} 页`;
  image.decoding = 'async';
  image.dataset.src = `/api/papers/${paper.id}/pages/${number}.png`;
  const placeholder = element('figcaption', '', 'pdf-placeholder');
  const message = element('span', '正在加载 PDF…');
  const retry = element('button', '重新加载');
  retry.type = 'button';
  retry.hidden = true;
  retry.addEventListener('click', () => {
    retry.hidden = true;
    message.textContent = '正在加载 PDF…';
    image.removeAttribute('src');
    image.src = image.dataset.src;
  });
  image.addEventListener('load', () => {
    image.classList.add('is-loaded');
    placeholder.hidden = true;
    onLoad?.();
  });
  image.addEventListener('error', () => {
    message.textContent = '这一页暂时无法预览。';
    retry.hidden = false;
    onError?.();
  });
  placeholder.append(message, retry);
  source.append(image, placeholder);
  if (previewObserver) previewObserver.observe(source);
  else {
    image.loading = 'lazy';
    image.src = image.dataset.src;
  }
  return {source, image};
}

function buildReaderPage(number) {
  const row = element('section', '', 'reader-page');
  const {source, image} = buildPDFPreview(number);
  const translation = element('div', '', 'translation-sheet is-empty');
  translation.setAttribute('role', 'group');
  translation.setAttribute('aria-label', `第 ${number} 页译文`);
  const translatedText = element('div', '', 'reader-text');
  translation.append(translatedText);
  row.append(source, translation);
  return {row, source, image, translation, translatedText, translationSource: '', layout: null};
}

function renderTranslation(page, text, number) {
  if (page.translationSource === text) return;
  page.translationSource = text;
  page.translation.classList.toggle('is-empty', !text);
  if (!text.includes(formulaMarker)) {
    page.translatedText.textContent = text;
    return;
  }
  const content = document.createDocumentFragment();
  text.split(formulaMarker).forEach((part, index) => {
    if (index) {
      const button = element('button', '查看原公式', 'formula-link');
      button.type = 'button';
      button.dataset.formulaPage = number;
      content.append(button);
    }
    content.append(document.createTextNode(part));
  });
  page.translatedText.replaceChildren(content);
}

function fitsLayoutRegion({box, copy, rotation}) {
  const boxBounds = box.getBoundingClientRect();
  const copyBounds = copy.getBoundingClientRect();
  return rotation ? copyBounds.width <= boxBounds.width + .25 && copy.scrollWidth <= box.clientHeight :
    copyBounds.height <= boxBounds.height + .25 && copy.scrollWidth <= box.clientWidth;
}

function setLayoutTextSize(region, fontSize, pageScale) {
  region.box.style.fontSize = `${fontSize}px`;
  const role = region.box.dataset.role;
  let leading = region.lineHeightPt > 0 ? Math.max(fontSize * 1.04,
    region.lineHeightPt * pageScale * fontSize / region.preferred) :
    fontSize * (role === 'body' ? 1.18 : 1.1);
  // Some publishers separate a wrapped heading with a full blank line. Carrying that
  // source baseline distance into a compact translated title can force a spurious overflow.
  if (role === 'title' || role === 'heading') leading = Math.min(leading, fontSize * 1.32);
  region.box.style.lineHeight = `${Math.min(leading, region.availableHeight)}px`;
}

function fitShortRegion(region, pageScale) {
  if (fitsLayoutRegion(region)) return true;
  setLayoutTextSize(region, region.minimum, pageScale);
  if (!fitsLayoutRegion(region)) {
    if (region.cellText && region.copy.textContent.length <= 16) {
      region.copy.style.letterSpacing = '-.06em';
      if (fitsLayoutRegion(region)) return true;
      region.copy.style.letterSpacing = '';
    }
    return false;
  }
  let lower = region.minimum;
  let upper = region.preferred;
  while (upper - lower > .15) {
    const size = (lower + upper) / 2;
    setLayoutTextSize(region, size, pageScale);
    if (fitsLayoutRegion(region)) lower = size;
    else upper = size;
  }
  setLayoutTextSize(region, lower, pageScale);
  return true;
}

function tightenBodyLeading(region) {
  const size = parseFloat(region.box.style.fontSize);
  const leading = parseFloat(region.box.style.lineHeight);
  const lines = Math.round(region.copy.getBoundingClientRect().height / leading);
  if (lines < 2) return false;
  const fitted = region.availableHeight / lines;
  if (fitted >= leading || fitted < Math.max(size, leading * .88)) return false;
  region.box.style.lineHeight = `${Math.max(0, fitted - .015)}px`;
  if (fitsLayoutRegion(region)) return true;
  region.box.style.lineHeight = `${leading}px`;
  return false;
}

function fitBodyCohort(regions, pageScale) {
  const scaleTo = (ratio) => {
    for (const region of regions) setLayoutTextSize(region, Math.max(region.minimum, ratio * region.preferred), pageScale);
  };
  let overflow = regions.filter((region) => !fitsLayoutRegion(region));
  let bestOverflow = overflow;
  let bestRatio = 1;
  let appliedRatio = 1;
  for (const ratio of [.95, .90, .85, .80]) {
    if (!overflow.length || regions[0].preferred * appliedRatio <= regions[0].minimum) break;
    scaleTo(ratio);
    appliedRatio = ratio;
    overflow = overflow.filter((region) => !fitsLayoutRegion(region));
    if (overflow.length < bestOverflow.length) {
      bestRatio = ratio;
      bestOverflow = overflow;
    }
  }
  if (appliedRatio !== bestRatio) scaleTo(bestRatio);
  return bestOverflow;
}

function fitLayoutText(layout) {
  if (!layout || !layout.image.classList.contains('is-loaded')) return;
  const displayWidth = layout.source.clientWidth;
  const displayHeight = layout.source.clientHeight;
  if (!displayWidth || !displayHeight || (layout.fittedWidth === displayWidth &&
    layout.fittedHeight === displayHeight && layout.fittedWidthPt === layout.widthPt)) return;
  layout.fittedWidth = displayWidth;
  layout.fittedHeight = displayHeight;
  layout.fittedWidthPt = layout.widthPt;
  const pageScale = displayWidth / layout.widthPt;
  const bodyCohorts = new Map();
  const otherRegions = [];
  for (const region of layout.regions) {
    if (region.rotation) {
      const {width, height} = region.box.getBoundingClientRect();
      region.cellText.style.width = `${height}px`;
      region.cellText.style.height = `${width}px`;
    }
  }
  for (const region of layout.regions) {
    const bounds = region.box.getBoundingClientRect();
    region.availableHeight = region.rotation ? bounds.width : bounds.height;
    region.minimum = region.cellText ? 4 : Math.min(7, Math.max(4, region.availableHeight / 1.12));
    region.copy.style.letterSpacing = '';
    region.preferred = Math.min(42, Math.max(region.minimum, .94 * region.fontPt * pageScale));
    if (region.box.dataset.role === 'heading') {
      region.preferred = Math.max(region.minimum, Math.min(region.preferred, region.availableHeight / 1.12));
    }
    setLayoutTextSize(region, region.preferred, pageScale);
    if (region.indentPt > 0) {
      const indent = Math.min(.24 * region.widthFraction * displayWidth, region.indentPt * pageScale);
      region.copy.style.textIndent = `${indent}px`;
    }
    region.box.classList.remove('is-overflow', 'is-overflow-empty');
    region.expand.hidden = true;
    if (region.bodyCohort) {
      if (!bodyCohorts.has(region.bodyCohort)) bodyCohorts.set(region.bodyCohort, []);
      bodyCohorts.get(region.bodyCohort).push(region);
    } else {
      otherRegions.push(region);
    }
  }
  const overflowRegions = otherRegions.filter((region) => !fitShortRegion(region, pageScale));
  for (const cohort of bodyCohorts.values()) {
    overflowRegions.push(...fitBodyCohort(cohort, pageScale).filter((region) => !tightenBodyLeading(region)));
  }
  for (const region of overflowRegions) {
    if (!region.cellText) {
      const leading = Number.parseFloat(getComputedStyle(region.copy).lineHeight);
      const lines = Math.floor((region.box.getBoundingClientRect().height + .01) / leading);
      region.copy.style.setProperty('--layout-visible-lines', String(Math.max(1, lines)));
      region.box.classList.toggle('is-overflow-empty', lines < 1);
    }
    region.box.classList.add('is-overflow');
    region.expand.hidden = false;
  }
}

function validLayoutRect(rect) {
  return Array.isArray(rect) && rect.length === 4 && rect.every(Number.isFinite) &&
    rect[0] >= 0 && rect[1] >= 0 && rect[2] > 0 && rect[3] > 0 &&
    rect[0] + rect[2] <= 1.000001 && rect[1] + rect[3] <= 1.000001;
}

function validLayoutRegion(region) {
  return typeof region?.text === 'string' && region.text.trim() && !region.text.includes(formulaMarker) &&
    validLayoutRect(region.rect);
}

function tableCellBounds(region) {
  const [x, y, width, height] = region.rect;
  if (!validLayoutRect(region.box)) return region.rect;
  const [left, top, availableWidth, availableHeight] = region.box;
  return left <= x && top <= y && left + availableWidth >= x + width - .000001 &&
    top + availableHeight >= y + height - .000001 ? region.box : region.rect;
}

function positionLayoutBox(element, [x, y, width, height]) {
  element.style.left = `${100 * x}%`;
  element.style.top = `${100 * y}%`;
  element.style.width = `${100 * width}%`;
  element.style.height = `${100 * height}%`;
}

// Printed abstracts and table headers sometimes sit on a uniform tinted panel.
// Sample the original raster once as each page loads, before masking its lettering.
function matchPageBackgrounds(image, regions) {
  if (!regions.length || !image.naturalWidth) return;
  const canvas = document.createElement('canvas');
  const scale = Math.min(1, 800 / Math.max(image.naturalWidth, image.naturalHeight));
  canvas.width = Math.max(1, Math.round(image.naturalWidth * scale));
  canvas.height = Math.max(1, Math.round(image.naturalHeight * scale));
  const context = canvas.getContext('2d', {willReadFrequently: true});
  if (!context) return;
  context.imageSmoothingEnabled = false;
  context.drawImage(image, 0, 0, canvas.width, canvas.height);
  const pixels = context.getImageData(0, 0, canvas.width, canvas.height).data;
  function samplePaper(rect) {
    const [x, y, w, h] = rect;
    const colors = new Map();
    let color = 0xffffff, votes = 0, light = 0;
    for (let row = 0; row < 7; row++) {
      const py = Math.min(canvas.height - 1, Math.floor((y + (row + .5) * h / 7) * canvas.height));
      for (let col = 0; col < 11; col++) {
        const px = Math.min(canvas.width - 1, Math.floor((x + (col + .5) * w / 11) * canvas.width));
        const i = 4 * (py * canvas.width + px);
        const [r, g, b] = [pixels[i], pixels[i + 1], pixels[i + 2]];
        if (Math.min(r, g, b) < 170 || pixels[i + 3] < 250) continue;
        light++;
        const sample = (r << 16) | (g << 8) | b;
        const count = (colors.get(sample) || 0) + 1;
        colors.set(sample, count);
        if (count > votes) { color = sample; votes = count; }
      }
    }
    return {color, votes, light};
  }
  for (const {box, maskRect, cellBounds} of regions) {
    const ink = samplePaper(maskRect);
    if (ink.color === 0xffffff) continue;
    if (ink.votes < 39) {
      // Dense lettering can hide much of the paper. Confirm the same shade in the
      // safe bounds of this table cell, using the original majority threshold.
      if (!cellBounds || ink.votes < 24 || ink.votes < .72 * ink.light) continue;
      const cell = samplePaper(cellBounds);
      if (cell.votes < 39 || cell.color !== ink.color) continue;
    }
    box.style.setProperty('--paper-background', '#' + ink.color.toString(16).padStart(6, '0'));
  }
}

function reflowLayoutBody(text) {
  const cjk = /[\p{Script=Han}\u3000-\u303f\uff00-\uffef]/u;
  return text.replace(/[ \t]*\r?\n(?:[ \t]*\r?\n)*[ \t]*/g, (wrap, offset) => {
    if (wrap.indexOf('\n') !== wrap.lastIndexOf('\n') || /\n(?:\t| {2})/.test(wrap)) return wrap;
    return cjk.test(text[offset - 1] ?? '') && cjk.test(text[offset + wrap.length] ?? '') ? '' : ' ';
  });
}

function layoutRegionCopy(text, role) {
  const copy = element('div', '', 'layout-region-text');
  if (role === 'table_cell') {
    copy.textContent = text;
    return copy;
  }
  if (role === 'title' || role === 'heading') {
    copy.setAttribute('role', 'heading');
    copy.setAttribute('aria-level', role === 'title' ? '2' : '3');
  }
  const citations = /[[［]\s*[1-9]\d{0,3}(?:\s*[,，、;；–—-]\s*[1-9]\d{0,3})*\s*[\]］]/g;
  let previous = 0;
  for (const match of text.matchAll(citations)) {
    copy.append(document.createTextNode(text.slice(previous, match.index)));
    copy.append(element('span', match[0], 'layout-citation'));
    previous = match.index + match[0].length;
  }
  copy.append(document.createTextNode(text.slice(previous)));
  return copy;
}

function removeLayout(page) {
  if (!page.layout) return;
  previewObserver?.unobserve(page.layout.source);
  layoutSizeObserver?.unobserve(page.layout.source);
  page.layout.source.remove();
  page.layout = null;
}

function setLayout(page, regions, number, width, height, widthPt) {
  const usableRegions = Array.isArray(regions) ? regions.filter(validLayoutRegion) : null;
  if (!usableRegions || (regions.length && !usableRegions.length)) {
    removeLayout(page);
    return;
  }
  const signature = JSON.stringify(usableRegions);
  if (page.layout?.signature !== signature) {
    removeLayout(page);
    const layer = element('div', '', 'layout-layer');
    layer.hidden = true;
    const {source, image} = buildPDFPreview(number, () => {
      if (page.layout !== layout) return;
      layer.hidden = false;
      fitLayoutText(layout);
      matchPageBackgrounds(image, layout.regions);
    }, () => {
      if (page.layout !== layout) return;
      const anchor = readerAnchor();
      layout.failed = true;
      applyReaderMode();
      restoreReaderAnchor(anchor);
    });
    source.classList.add('layout-preview');
    image.classList.add('layout-base');
    const elements = usableRegions.map((region) => {
      const box = element('div', '', 'layout-region');
      const role = ['title', 'heading', 'table_cell'].includes(region.role) ? region.role : 'body';
      const isCell = role === 'table_cell';
      const bounds = isCell ? tableCellBounds(region) : region.rect;
      box.dataset.role = role;
      if (role === 'body' && bounds[2] >= .32 && bounds[3] >= .04) box.classList.add('is-prose-block');
      box.classList.toggle('is-bold', region.bold === true);
      box.classList.toggle('is-italic', region.italic === true);
      positionLayoutBox(box, bounds);
      const text = role === 'body' ? reflowLayoutBody(region.text) : region.text;
      const copy = layoutRegionCopy(text, role);
      const rotation = isCell && [-90, 90].includes(region.rotation) ? region.rotation : 0;
      let cellText = null;
      if (isCell) {
        const [x, y, width, height] = bounds;
        const [maskX, maskY, maskWidth, maskHeight] = region.rect;
        const mask = element('div', '', 'layout-cell-mask');
        mask.setAttribute('aria-hidden', 'true');
        positionLayoutBox(mask, [(maskX - x) / width, (maskY - y) / height, maskWidth / width, maskHeight / height]);
        cellText = element('div', '', 'layout-cell-text');
        if (rotation) {
          cellText.classList.add('is-rotated');
          cellText.style.setProperty('--cell-rotation', `${rotation}deg`);
        }
        box.style.textAlign = ['left', 'center', 'right'].includes(region.align) ? region.align : 'left';
        cellText.append(copy);
        box.append(mask, cellText);
      } else {
        box.append(copy);
      }
      const expand = element('button', '译', 'layout-region-expand');
      expand.type = 'button';
      expand.hidden = true;
      expand.title = '查看完整译文';
      expand.setAttribute('aria-label', '查看完整译文');
      expand.addEventListener('click', () => {
        if (layoutTextDialog.open) return;
        layoutTextTrigger = expand;
        layoutTextContent.textContent = text;
        layoutTextDialog.showModal();
        layoutTextDialog.scrollTop = 0;
      });
      box.append(expand);
      layer.append(box);
      const fallbackFontPt = bodyFontPt * (role === 'title' ? 1.6 : role === 'heading' ? 1.2 : 1);
      const sourceFontPt = Number.isFinite(region.font_pt) && region.font_pt > 0 ? region.font_pt : fallbackFontPt;
      const fontPt = role === 'body' ? Math.round(sourceFontPt * 2) / 2 : sourceFontPt;
      const lineHeightPt = Number.isFinite(region.line_height_pt) && region.line_height_pt > 0 &&
        region.line_height_pt < fontPt * 3 ? region.line_height_pt : 0;
      const indentPt = role === 'body' && !/^\s/.test(region.text) && Number.isFinite(region.first_line_indent) &&
        region.first_line_indent > 0 ? region.first_line_indent : 0;
      const bodyCohort = role === 'body' ? `${fontPt}:${Math.round(50 * bounds[0])}` : '';
      return {box, copy, expand, cellText, rotation, fontPt, lineHeightPt, indentPt, bodyCohort,
        maskRect: region.rect, cellBounds: isCell && bounds !== region.rect ? bounds : null, widthFraction: bounds[2]};
    });
    const layout = {source, image, signature, regions: elements, widthPt, failed: false};
    page.layout = layout;
    source.append(layer);
    page.translation.append(source);
    visibleLayouts.set(source, layout);
    layoutSizeObserver?.observe(source);
  }
  page.layout.widthPt = widthPt;
  if (page.layout.image.width !== width) page.layout.image.width = width;
  if (page.layout.image.height !== height) page.layout.image.height = height;
  fitLayoutText(page.layout);
}

function showsLayout(page) {
  return mode !== 'flow' && !!page.layout && !page.layout.failed;
}

function openFormulaPage(trigger) {
  const page = readerPages[Number(trigger.dataset.formulaPage) - 1];
  if (!paper || !page || formulaDialog.open) return;
  const image = document.createElement('img');
  image.alt = '原版 PDF 公式所在页';
  image.hidden = true;
  image.addEventListener('load', () => {
    if (!image.isConnected) return;
    formulaStatus.hidden = true;
    image.hidden = false;
  }, {once: true});
  image.addEventListener('error', () => {
    if (image.isConnected) formulaStatus.textContent = '暂时无法加载公式所在页。';
  }, {once: true});
  formulaStatus.textContent = '正在加载原页…';
  formulaStatus.hidden = false;
  formulaPreview.replaceChildren(image);
  formulaTrigger = trigger;
  formulaDialog.showModal();
  formulaDialog.scrollTop = 0;
  image.src = page.image.dataset.src;
}

function placeReaderPages() {
  if (splitReader) {
    for (const page of readerPages) {
      sourceColumn.append(page.source);
      translationColumn.append(page.translation);
    }
    readerBody.replaceChildren(sourceColumn, translationColumn);
  } else {
    for (const page of readerPages) page.row.append(page.source, page.translation);
    readerBody.replaceChildren(...readerPages.map((page) => page.row));
  }
}

function pageInColumn(page, column) {
  if (!column) return page.row;
  return column === sourceColumn ? page.source : page.translation;
}

function readerViewportTop(column) {
  return column ? column.getBoundingClientRect().top :
    Math.max(0, byId('reader-nav').getBoundingClientRect().bottom);
}

function readerAnchor(column = splitReader ? activeColumn : null) {
  if (!readerPages.length) return null;
  const top = readerViewportTop(column);
  let low = 0;
  let high = readerPages.length;
  while (low < high) {
    const mid = Math.floor((low + high) / 2);
    if (pageInColumn(readerPages[mid], column).getBoundingClientRect().bottom <= top) low = mid + 1;
    else high = mid;
  }
  if (low >= readerPages.length) return null;
  const bounds = pageInColumn(readerPages[low], column).getBoundingClientRect();
  if (!column && bounds.top >= window.innerHeight) return null;
  return {
    index: low,
    progress: bounds.height ? Math.max(0, (top - bounds.top) / bounds.height) : 0,
    leading: Math.max(0, bounds.top - top),
  };
}

function scrollReaderColumn(column, position) {
  const clamped = Math.min(Math.max(0, position), Math.max(0, column.scrollHeight - column.clientHeight));
  if (Math.abs(clamped - column.scrollTop) < 1) return;
  column.scrollTop = clamped;
  mirroredScroll.set(column, column.scrollTop);
}

function restoreReaderAnchor(anchor, column = null) {
  if (!anchor || !readerPages[anchor.index]) return;
  if (splitReader && !column) {
    restoreReaderAnchor(anchor, sourceColumn);
    restoreReaderAnchor(anchor, translationColumn);
    return;
  }
  const bounds = pageInColumn(readerPages[anchor.index], column).getBoundingClientRect();
  const shift = bounds.top + bounds.height * anchor.progress - readerViewportTop(column) - anchor.leading;
  if (column) scrollReaderColumn(column, column.scrollTop + shift);
  else if (Math.abs(shift) >= 1) window.scrollBy(0, shift);
}

function syncReaderColumn(column) {
  const mirrored = mirroredScroll.get(column);
  mirroredScroll.delete(column);
  if (!splitReader || mirrored === column.scrollTop) return;
  activeColumn = column;
  cancelAnimationFrame(syncFrame);
  syncFrame = requestAnimationFrame(() => {
    if (!splitReader) return;
    const partner = column === sourceColumn ? translationColumn : sourceColumn;
    if (column.scrollTop <= 0.5) scrollReaderColumn(partner, 0);
    else if (column.scrollTop + column.clientHeight >= column.scrollHeight - 1) {
      scrollReaderColumn(partner, partner.scrollHeight);
    } else {
      restoreReaderAnchor(readerAnchor(column), partner);
    }
  });
}

function applyReaderMode() {
  byId('reader').dataset.readerMode = mode;
  readerBody.dataset.readerMode = mode;
  const useColumns = mode === 'both' && wideReader.matches;
  if (useColumns !== splitReader) {
    cancelAnimationFrame(syncFrame);
    mirroredScroll.delete(sourceColumn);
    mirroredScroll.delete(translationColumn);
    splitReader = useColumns;
    readerBody.classList.toggle('is-split', splitReader);
    placeReaderPages();
    if (splitReader) {
      activeColumn = sourceColumn;
      scrollReaderColumn(sourceColumn, 0);
      scrollReaderColumn(translationColumn, 0);
    }
  }
  for (const page of readerPages) {
    page.source.hidden = mode === 'translation' || mode === 'flow';
    page.translation.hidden = mode === 'source';
    const displayLayout = showsLayout(page);
    page.translation.classList.toggle('is-layout', displayLayout);
    page.translation.classList.toggle('is-layout-fallback', !displayLayout && !!page.translationSource &&
      (mode === 'translation' || mode === 'both'));
    page.translatedText.hidden = displayLayout;
    if (page.layout) {
      page.layout.source.hidden = !displayLayout;
      if (!layoutSizeObserver && displayLayout) fitLayoutText(page.layout);
    }
  }
  document.querySelectorAll('[data-mode]').forEach((button) => {
    button.setAttribute('aria-pressed', String(button.dataset.mode === mode));
  });
  const status = byId('reader-status');
  const hasTranslation = readerPages.some((page) => page.translationSource || page.layout?.regions.length);
  const hasLayout = readerPages.some((page) => showsLayout(page) && page.layout.regions.length);
  const hasTextFallback = readerPages.some((page) => page.translationSource && !showsLayout(page));
  let message = '';
  if (!readerPages.length) message = layoutFailed ? '暂时无法预览，可下载原件查看。' : '正在准备 PDF 预览…';
  else if (mode !== 'source' && !hasTranslation) message = '暂无译文。';
  else if (mode !== 'source' && mode !== 'flow' && hasTextFallback) {
    message = hasLayout ? '部分页面使用文字译文。' : '这篇文献使用文字译文。';
  }
  status.hidden = !message;
  if (status.textContent !== message) status.textContent = message;
}

function renderReader() {
  if (!paper) return;
  const count = pageSizes.length || paper.page_count || paper.pages.length;
  byId('reader').hidden = false;
  byId('reader-nav').hidden = !count;
  byId('reader-copy').hidden = !paper.pages.some((text) => text && text.trim());

  const anchor = readerAnchor();
  while (readerPages.length < count) {
    const page = buildReaderPage(readerPages.length + 1);
    if (splitReader) {
      sourceColumn.append(page.source);
      translationColumn.append(page.translation);
    } else {
      readerBody.append(page.row);
    }
    readerPages.push(page);
  }
  while (readerPages.length > count) {
    const page = readerPages.pop();
    previewObserver?.unobserve(page.source);
    removeLayout(page);
    page.row.remove();
    page.source.remove();
    page.translation.remove();
  }
  const layouts = paper.layout_translations ?? {};
  const hasSupportedPage = Object.values(layouts).some((regions) => Array.isArray(regions) && regions.some(validLayoutRegion));
  readerPages.forEach((page, index) => {
    const size = pageSizes[index];
    const width = size?.[0] > 0 ? Math.max(1, Math.round(size[0])) : 210;
    const height = size?.[1] > 0 ? Math.max(1, Math.round(size[1])) : 297;
    if (page.image.getAttribute('width') !== String(width)) page.image.width = width;
    if (page.image.getAttribute('height') !== String(height)) page.image.height = height;
    const points = pagePoints[index]?.[0];
    const widthPt = Number.isFinite(points) && points > 0 ? points : 792 * width / Math.max(width, height);
    // Percent of the original page width, with a small adjustment for CJK glyph size.
    const bodyInPage = String(94 * bodyFontPt / widthPt);
    if (page.translation.style.getPropertyValue('--pdf-body-in-page') !== bodyInPage) {
      page.translation.style.setProperty('--pdf-body-in-page', bodyInPage);
    }
    const text = paper.translations[index + 1]?.join('\n\n') || '';
    const regions = layouts[index + 1];
    // PDFKit emits an object replacement character for embedded figures.
    const hasEmbeddedObject = paper.pages[index]?.includes('\uFFFC');
    const originalOnly = hasEmbeddedObject || (hasSupportedPage && paper.phase === 'translated' && !text);
    renderTranslation(page, text, index + 1);
    setLayout(page, regions ?? (originalOnly ? [] : null), index + 1, width, height, widthPt);
  });
  applyReaderMode();
  restoreReaderAnchor(anchor);
}

async function copyReaderSource() {
  const text = paper?.pages.filter((page) => page && page.trim()).join('\n\n');
  if (!text) return;
  const button = byId('reader-copy');
  const version = layoutVersion;
  try {
    await navigator.clipboard.writeText(text);
  } catch {
    if (version !== layoutVersion) return;
    const dialog = byId('reader-copy-dialog');
    const textField = byId('reader-copy-text');
    textField.value = text;
    if (!dialog.open) dialog.showModal();
    textField.select();
    return;
  }
  if (version !== layoutVersion) return;
  button.textContent = '已复制';
  clearTimeout(copyFeedback);
  copyFeedback = setTimeout(() => { button.textContent = '复制原文'; }, 1500);
}

async function fetchLayout(id, version) {
  try {
    const result = await api(`/api/papers/${id}/layout`);
    if (version !== layoutVersion) return;
    pageSizes = Array.isArray(result.page_sizes) ? result.page_sizes : [];
    pagePoints = Array.isArray(result.page_points) ? result.page_points : [];
    bodyFontPt = Number.isFinite(result.body_font_pt) && result.body_font_pt > 0 ? result.body_font_pt : defaultBodyFontPt;
    layoutFailed = !pageSizes.length;
  } catch {
    if (version !== layoutVersion) return;
    layoutFailed = true;
  }
  renderReader();
}

async function refresh(resetDetail = false) {
  refreshRequest?.abort();
  const request = new AbortController();
  refreshRequest = request;
  const timeout = setTimeout(() => request.abort(), 30000);
  const readOptions = {signal: request.signal};
  const terms = new URLSearchParams({q: search.value, tag: tagFilter.value, offset: position});
  try {
    const [settings, data] = await Promise.all([
      api('/api/settings', readOptions),
      api(selected ? `/api/papers/${selected}` : `/api/papers?${terms}`, readOptions),
    ]);
    if (refreshRequest !== request || request.signal.aborted) return;
    const configChanged = JSON.stringify(settings) !== JSON.stringify(config);
    config = settings;
    renderConfig();
    if (!selected) {
      renderList(data);
      return;
    }
    if (resetDetail || configChanged || JSON.stringify(data) !== JSON.stringify(paper)) {
      paper = data;
      if (resetDetail && !selectedReaderModes.has(selected) &&
        Object.values(paper.layout_translations ?? {}).some((regions) =>
          Array.isArray(regions) && regions.some(validLayoutRegion))) mode = 'both';
      renderPaper();
    }
    byId('detail').hidden = false;
  } catch (error) {
    if (refreshRequest === request && !request.signal.aborted) notify(error.message);
  } finally {
    clearTimeout(timeout);
    request.abort();
    if (refreshRequest === request) refreshRequest = null;
  }
}

function poll() {
  if (!document.hidden && !uploading && !modifying && !leaving && !refreshRequest) refresh();
}

function navigate() {
  if (deleteDialog.open) deleteDialog.close();
  if (retranslateDialog.open) retranslateDialog.close();
  if (byId('reader-copy-dialog').open) byId('reader-copy-dialog').close();
  if (formulaDialog.open) {
    formulaTrigger = null;
    formulaDialog.close();
  }
  if (layoutTextDialog.open) {
    layoutTextTrigger = null;
    layoutTextDialog.close();
  }
  clearTimeout(copyFeedback);
  byId('reader-copy').textContent = '复制原文';
  try { selected = /^#文献-([1-9]\d{0,14})$/.exec(decodeURIComponent(location.hash))?.[1] || ''; }
  catch { selected = ''; }
  paper = null;
  mode = selectedReaderModes.get(selected) ?? 'source';
  pageSizes = [];
  pagePoints = [];
  bodyFontPt = defaultBodyFontPt;
  layoutFailed = false;
  const currentLayout = ++layoutVersion;
  previewObserver?.disconnect();
  layoutSizeObserver?.disconnect();
  cancelAnimationFrame(syncFrame);
  readerPages.length = 0;
  sourceColumn.replaceChildren();
  translationColumn.replaceChildren();
  readerBody.replaceChildren();
  readerBody.classList.remove('is-split');
  splitReader = false;
  byId('reader').hidden = true;
  notify();
  form.hidden = true;
  byId('detail').hidden = true;
  byId('library').hidden = Boolean(selected);
  byId('library-hero').hidden = Boolean(selected);
  byId('workspace').classList.toggle('is-reading', Boolean(selected));
  window.scrollTo(0, 0);
  refresh(true);
  if (selected) fetchLayout(selected, currentLayout);
}

async function upload(files) {
  if (uploading || !files.length) return;
  uploading = true;
  fileInput.disabled = true;
  let added = 0;
  let duplicates = 0;
  const failures = [];
  for (const [index, file] of Array.from(files).entries()) {
    notify(`正在上传 ${index + 1}/${files.length} · ${file.name}`);
    try {
      if (file.size > config.limit_mb * 1024 * 1024) throw new Error(`超过 ${config.limit_mb} MB`);
      const data = await api('/api/papers', {method: 'POST', body: file,
        headers: {'Content-Type': 'application/pdf', 'X-Filename': encodeURIComponent(file.name)}});
      if (data.duplicate) duplicates++;
      else added++;
    } catch (error) { failures.push(`${file.name}（${error.message}）`); }
  }
  uploading = false;
  fileInput.disabled = false;
  fileInput.value = '';
  if (added) position = 0;
  notify([added ? `已接收 ${added} 份` : '', duplicates ? `${duplicates} 份已在库中` : '',
    failures.length ? `上传失败 ${failures.join('、')}` : ''].filter(Boolean).join(' · '));
  refresh();
}

async function updatePaper(action, options) {
  if (!paper || modifying) return;
  modifying = true;
  const current = paper.id;
  try {
    const result = await api(`/api/papers/${current}${action}`, options);
    if (!action) form.hidden = true;
    if (action === '/identify-title' && paper?.id === current) {
      notify(result.changed ? '已更新文献标题。' : '没有找到更可靠的标题，可在「编辑资料」中修改。');
    }
    await refresh();
  } catch (error) { notify(error.message); }
  finally { modifying = false; }
}

async function retranslateBody() {
  if (!paper || modifying || !retranslateDialog.open) return;
  const {id} = paper;
  const errorMessage = byId('retranslate-error');
  errorMessage.hidden = true;
  modifying = true;
  retranslateCancel.disabled = true;
  retranslateConfirm.disabled = true;
  try {
    const result = await api(`/api/papers/${id}/retranslate-body`, {method: 'POST'});
    if (!result.queued) throw new Error('未能加入正文重译队列，请重试。');
    if (selected === String(id)) {
      retranslateDialog.close();
      notify('已加入正文重译队列。');
    }
    await refresh();
  } catch (error) {
    if (retranslateDialog.open && paper?.id === id) {
      errorMessage.textContent = error.message;
      errorMessage.hidden = false;
    }
  } finally {
    modifying = false;
    retranslateCancel.disabled = false;
    retranslateConfirm.disabled = false;
    if (retranslateDialog.open) retranslateCancel.focus();
  }
}

async function deletePaper() {
  if (!paper || modifying || !deleteDialog.open) return;
  const {id, title} = paper;
  const errorMessage = byId('delete-error');
  errorMessage.hidden = true;
  modifying = true;
  deleteCancel.disabled = true;
  deleteConfirm.disabled = true;
  deleteConfirm.textContent = '正在删除…';
  try {
    const result = await api(`/api/papers/${id}`, {method: 'DELETE'});
    if (!result.deleted) throw new Error('无法确认删除结果，请重试。');
    if (selected === String(id)) {
      position = 0;
      listVersion = '';
      results.replaceChildren();
      byId('pager').hidden = true;
      history.replaceState(null, '', location.pathname + location.search);
      navigate();
      notify(`已删除「${title}」。`);
      byId('notice').focus({preventScroll: true});
    } else if (!selected) {
      refresh();
    }
  } catch (error) {
    if (deleteDialog.open && paper?.id === id) {
      errorMessage.textContent = error.message;
      errorMessage.hidden = false;
    }
  } finally {
    modifying = false;
    deleteCancel.disabled = false;
    deleteConfirm.disabled = false;
    deleteConfirm.textContent = '删除文献';
    if (deleteDialog.open) deleteCancel.focus();
  }
}

fileInput.addEventListener('change', () => upload(fileInput.files));
const drop = byId('drop');
drop.addEventListener('dragover', (event) => { event.preventDefault(); drop.classList.add('dragging'); });
drop.addEventListener('dragleave', (event) => { if (!drop.contains(event.relatedTarget)) drop.classList.remove('dragging'); });
drop.addEventListener('drop', (event) => { event.preventDefault(); drop.classList.remove('dragging'); upload(event.dataTransfer.files); });
search.addEventListener('input', () => {
  clearTimeout(searchDelay);
  position = 0;
  searchDelay = setTimeout(refresh, 250);
});
tagFilter.addEventListener('change', () => { position = 0; refresh(); });
byId('prev').addEventListener('click', () => { position = Math.max(0, position - 40); refresh(); });
byId('next').addEventListener('click', () => { position += 40; refresh(); });
byId('back').addEventListener('click', () => { location.hash = ''; });
document.querySelectorAll('[data-mode]').forEach((button) => button.addEventListener('click', () => {
  if (selected) selectedReaderModes.set(selected, button.dataset.mode);
  if (button.dataset.mode === mode) return;
  const anchor = readerAnchor();
  mode = button.dataset.mode;
  applyReaderMode();
  if (splitReader && anchor) byId('reader').scrollIntoView({block: 'start'});
  restoreReaderAnchor(anchor);
}));
wideReader.addEventListener('change', () => {
  if (mode !== 'both' || !paper) return;
  const anchor = readerAnchor();
  applyReaderMode();
  restoreReaderAnchor(anchor);
});
for (const column of [sourceColumn, translationColumn]) {
  column.addEventListener('scroll', () => syncReaderColumn(column), {passive: true});
}
byId('reader-copy').addEventListener('click', copyReaderSource);
byId('reader-copy-dialog').addEventListener('close', () => {
  byId('reader-copy-text').value = '';
});
readerBody.addEventListener('click', (event) => {
  const trigger = event.target.closest('button[data-formula-page]');
  if (trigger) openFormulaPage(trigger);
});
formulaDialog.addEventListener('close', () => {
  if (formulaDialog.open) return;
  formulaPreview.querySelector('img')?.removeAttribute('src');
  formulaPreview.replaceChildren();
  if (formulaTrigger?.isConnected) formulaTrigger.focus({preventScroll: true});
  formulaTrigger = null;
});
layoutTextDialog.addEventListener('close', () => {
  if (layoutTextDialog.open) return;
  layoutTextContent.textContent = '';
  if (layoutTextTrigger?.isConnected) layoutTextTrigger.focus({preventScroll: true});
  layoutTextTrigger = null;
});
if (!layoutSizeObserver) {
  window.addEventListener('resize', () => readerPages.forEach((page) => fitLayoutText(page.layout)));
}
byId('identify-title').addEventListener('click', async (event) => {
  const button = event.currentTarget;
  button.disabled = true;
  await updatePaper('/identify-title', {method: 'POST'});
  button.disabled = false;
});
byId('edit').addEventListener('click', () => {
  if (!paper) return;
  form.elements.title.value = paper.title;
  form.elements.title_zh.value = paper.title_zh || '';
  form.elements.doi.value = paper.doi;
  form.elements.tags.value = paper.tags.join('，');
  form.hidden = false;
  form.elements.title.focus();
});
byId('cancel-edit').addEventListener('click', () => { form.hidden = true; });
form.addEventListener('submit', (event) => {
  event.preventDefault();
  const fields = Object.fromEntries(new FormData(form));
  fields.tags = fields.tags.split(/[，,]/);
  updatePaper('', {method: 'PATCH', body: JSON.stringify(fields), headers: {'Content-Type': 'application/json'}});
});
byId('translate').addEventListener('click', () => {
  if (paper?.done && paper.language !== config.language && !confirm('改译后，本篇文献的现有译文将被替换。继续吗？')) return;
  updatePaper('/translation', {method: 'POST'});
});
byId('retranslate-body').addEventListener('click', () => {
  if (!config.enabled || !needsBodyRetranslation(paper) || modifying || retranslateDialog.open) return;
  const layout = config.translation_body_version >= 3;
  byId('retranslate-heading').textContent = layout ? '生成版面译文？' : '重新翻译正文？';
  byId('retranslate-scope').textContent = layout ?
    '可识别的正文会生成版面译文。重译会替换已有译文并产生新的 API 用量。' :
    '按新版规则重译正文，会替换已有译文并产生新的 API 用量。';
  retranslateConfirm.textContent = layout ? '生成版面译文' : '重新翻译正文';
  byId('retranslate-title').textContent = paper.title;
  byId('retranslate-error').hidden = true;
  retranslateDialog.showModal();
});
retranslateDialog.addEventListener('cancel', (event) => {
  if (retranslateConfirm.disabled) event.preventDefault();
});
retranslateCancel.addEventListener('click', () => retranslateDialog.close());
retranslateConfirm.addEventListener('click', retranslateBody);
byId('retry').addEventListener('click', () => updatePaper('/retry', {method: 'POST'}));
byId('delete-paper').addEventListener('click', () => {
  if (!paper || modifying || deleteDialog.open) return;
  byId('delete-title').textContent = paper.title;
  byId('delete-error').hidden = true;
  deleteDialog.showModal();
});
deleteDialog.addEventListener('cancel', (event) => {
  if (deleteConfirm.disabled) event.preventDefault();
});
deleteCancel.addEventListener('click', () => deleteDialog.close());
deleteConfirm.addEventListener('click', deletePaper);
byId('sign-out').addEventListener('click', async (event) => {
  const button = event.currentTarget;
  button.disabled = true;
  try {
    await api('/api/session/logout', {method: 'POST'});
    goToLogin();
  } catch (error) {
    if (!leaving) notify(error.message);
    button.disabled = false;
  }
});
window.addEventListener('hashchange', navigate);
document.addEventListener('visibilitychange', poll);
window.addEventListener('focus', poll);
navigate();
setInterval(poll, 4500);
