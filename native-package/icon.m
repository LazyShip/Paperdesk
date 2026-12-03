#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>

static void accent(CGContextRef context, CGFloat alpha) {
    CGContextSetRGBStrokeColor(context, 0.95, 0.96, 0.87, alpha);
}

static void line(CGContextRef context, CGFloat fromX, CGFloat fromY, CGFloat toX, CGFloat toY) {
    CGContextMoveToPoint(context, fromX, fromY);
    CGContextAddLineToPoint(context, toX, toY);
    CGContextStrokePath(context);
}

static NSData *drawIcon(size_t size) {
    CGColorSpaceRef color = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(NULL, size, size, 8, size * 4, color,
                                                 kCGImageAlphaPremultipliedLast);
    if (!context) {
        CGColorSpaceRelease(color);
        return nil;
    }
    CGContextScaleCTM(context, size / 1024.0, size / 1024.0);
    CGPathRef tile = CGPathCreateWithRoundedRect(CGRectMake(100, 100, 824, 824), 184, 184, NULL);
    CGContextSaveGState(context);
    CGContextSetShadowWithColor(context, CGSizeMake(0, -16), 32,
                                [NSColor colorWithSRGBRed:0.05 green:0.13 blue:0.10 alpha:0.36].CGColor);
    CGContextSetRGBFillColor(context, 0.12, 0.29, 0.23, 1);
    CGContextAddPath(context, tile);
    CGContextFillPath(context);
    CGContextRestoreGState(context);
    CGContextSaveGState(context);
    CGContextAddPath(context, tile);
    CGContextClip(context);
    const CGFloat colors[] = {0.12, 0.27, 0.22, 1, 0.31, 0.49, 0.40, 1};
    CGGradientRef gradient = CGGradientCreateWithColorComponents(color, colors, NULL, 2);
    CGContextDrawLinearGradient(context, gradient, CGPointMake(870, 140), CGPointMake(130, 910), 0);
    CGContextRestoreGState(context);
    CGContextAddPath(context, tile);
    CGContextSetRGBStrokeColor(context, 0.12, 0.25, 0.20, 0.70);
    CGContextSetLineWidth(context, 5);
    CGContextStrokePath(context);

    CGPathRef book = CGPathCreateWithRoundedRect(CGRectMake(325, 266, 374, 491), 52, 52, NULL);
    CGContextAddPath(context, book);
    accent(context, 1);
    CGContextSetLineWidth(context, 42);
    CGContextStrokePath(context);
    CGContextSetLineCap(context, kCGLineCapRound);
    CGContextSetLineWidth(context, 25);
    line(context, 395, 307, 395, 716);
    CGContextSetLineWidth(context, 29);
    line(context, 462, 610, 607, 610);
    accent(context, 0.72);
    line(context, 462, 526, 571, 526);

    CGImageRef image = CGBitmapContextCreateImage(context);
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, CFSTR("public.png"), 1, NULL);
    BOOL success = destination && image;
    if (success) {
        CGImageDestinationAddImage(destination, image, NULL);
        success = CGImageDestinationFinalize(destination);
    }
    if (destination) CFRelease(destination);
    if (image) CGImageRelease(image);
    CGPathRelease(book);
    CGGradientRelease(gradient);
    CGPathRelease(tile);
    CGContextRelease(context);
    CGColorSpaceRelease(color);
    return success ? data : nil;
}

static void appendLength(NSMutableData *data, NSUInteger length) {
    uint32_t bigEndian = CFSwapInt32HostToBig((uint32_t)length);
    [data appendBytes:&bigEndian length:sizeof(bigEndian)];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc != 2) return 2;
        // ICNS chunks contain a four-byte type, a big-endian size, and a PNG representation.
        const struct { char type[5]; size_t pixels; } variants[] = {
            {"icp4", 16}, {"icp5", 32}, {"ic11", 32}, {"ic12", 64}, {"ic07", 128},
            {"ic08", 256}, {"ic13", 256}, {"ic09", 512}, {"ic14", 512}, {"ic10", 1024},
        };
        NSMutableData *chunks = [NSMutableData data];
        for (size_t i = 0; i < sizeof(variants) / sizeof(variants[0]); i++) {
            NSData *png = drawIcon(variants[i].pixels);
            if (!png) return 1;
            [chunks appendBytes:variants[i].type length:4];
            appendLength(chunks, 8 + png.length);
            [chunks appendData:png];
        }
        NSMutableData *file = [NSMutableData dataWithBytes:"icns" length:4];
        appendLength(file, 8 + chunks.length);
        [file appendData:chunks];
        return [file writeToFile:@(argv[1]) atomically:YES] ? 0 : 1;
    }
}
