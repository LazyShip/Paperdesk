'use strict';

const form = document.getElementById('login-form');
const password = document.getElementById('password');
const toggle = document.getElementById('toggle-password');
const submit = document.getElementById('login-submit');
const error = document.getElementById('login-error');
const opening = document.getElementById('opening');
const fragment = location.hash.slice(1);
const ticket = /^[A-Za-z0-9_-]{32}$/.test(fragment) ? fragment : '';
let destination = '/';
try {
  if (/^文献-[1-9]\d{0,14}$/.test(decodeURIComponent(fragment))) destination += location.hash;
} catch { /* Ignore a malformed fragment. */ }
if (fragment) history.replaceState(null, '', '/login');

function showError(message = '', invalid = false) {
  error.textContent = message;
  error.hidden = !message;
  if (invalid) password.setAttribute('aria-invalid', 'true');
  else password.removeAttribute('aria-invalid');
}

async function signIn(credentials) {
  const response = await fetch('/api/session', {
    method: 'POST',
    credentials: 'same-origin',
    headers: {'Content-Type': 'application/json', 'X-Paperdesk': '1'},
    body: JSON.stringify(credentials),
  });
  if (response.ok) {
    location.replace(destination);
    return null;
  }
  const payload = await response.json().catch(() => ({}));
  return {status: response.status, message: payload.error || '暂时无法登录，请重试。'};
}

toggle.addEventListener('click', () => {
  const revealed = password.type === 'password';
  password.type = revealed ? 'text' : 'password';
  toggle.textContent = revealed ? '隐藏' : '显示';
  toggle.setAttribute('aria-pressed', String(revealed));
});

password.addEventListener('input', () => showError());
form.addEventListener('submit', async (event) => {
  event.preventDefault();
  if (submit.disabled) return;
  const candidate = password.value.trim();
  if (!candidate) {
    showError('请输入访问密码。', true);
    password.focus();
    return;
  }
  showError();
  form.setAttribute('aria-busy', 'true');
  submit.disabled = true;
  submit.textContent = '正在登录…';
  try {
    const failure = await signIn({password: candidate});
    if (!failure) return;
    showError(failure.message, failure.status === 401);
    if (failure.status === 401) { password.focus(); password.select(); }
  } catch {
    showError('无法连接文献库，请重试。');
  }
  form.removeAttribute('aria-busy');
  submit.disabled = false;
  submit.textContent = '进入文献库';
});

if (ticket) {
  form.hidden = true;
  opening.hidden = false;
  (async () => {
    try {
      const failure = await signIn({ticket});
      if (!failure) return;
      showError(failure.status === 401 ? '请重新从阅档打开，或输入访问密码。' : failure.message);
    } catch {
      showError('无法连接文献库，请重试。');
    }
    form.hidden = false;
    opening.hidden = true;
  })();
}
