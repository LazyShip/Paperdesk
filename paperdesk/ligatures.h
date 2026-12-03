#import <PDFKit/PDFKit.h>

// Returns an in-memory, extraction-only view when a simple Type 1 ligature font
// can be decoded from its own Unicode map and represented in its companion face.
PDFDocument *PDDocumentWithReadableLigatures(PDFDocument *original, NSURL *originalURL);
