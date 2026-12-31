#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#include <math.h>

static NSBitmapImageRep *render_icon(int size) {
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL
                      pixelsWide:size
                      pixelsHigh:size
                   bitsPerSample:8
                 samplesPerPixel:4
                        hasAlpha:YES
                        isPlanar:NO
                  colorSpaceName:NSCalibratedRGBColorSpace
                     bytesPerRow:0
                    bitsPerPixel:0];
    if (!rep) return nil;

    NSGraphicsContext *ctx = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    [NSGraphicsContext saveGraphicsState];
    [NSGraphicsContext setCurrentContext:ctx];
    CGContextRef cg = ctx.CGContext;
    CGContextSetAllowsAntialiasing(cg, true);
    CGContextSetShouldAntialias(cg, true);

    CGFloat s = (CGFloat)size;
    // Standard macOS icon squircle inset (~10% margin on 1024 grid)
    CGFloat pad = s * 0.0975;
    CGFloat box = s - pad * 2.0;
    CGFloat corner = box * 0.2237;
    CGRect tile = CGRectMake(pad, pad, box, box);

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();

    // Soft outer drop shadow on larger sizes
    if (size >= 64) {
        CGContextSaveGState(cg);
        CGColorRef shadowColor = CGColorCreate(cs, (CGFloat[]){0.0, 0.0, 0.0, 0.48});
        CGContextSetShadowWithColor(cg, CGSizeMake(0, -s * 0.018), s * 0.036, shadowColor);
        NSBezierPath *sp = [NSBezierPath bezierPathWithRoundedRect:tile xRadius:corner yRadius:corner];
        [[NSColor colorWithRed:0.05 green:0.05 blue:0.07 alpha:1.0] setFill];
        [sp fill];
        CGColorRelease(shadowColor);
        CGContextRestoreGState(cg);
    }

    // Clip to rounded icon tile
    NSBezierPath *clip = [NSBezierPath bezierPathWithRoundedRect:tile xRadius:corner yRadius:corner];
    CGContextSaveGState(cg);
    [clip addClip];

    // Deep obsidian vertical gradient
    CGFloat bgColors[] = {
        0.042, 0.042, 0.058, 1.0,
        0.078, 0.076, 0.102, 1.0,
        0.028, 0.028, 0.038, 1.0,
    };
    CGFloat bgLocs[] = {0.0, 0.55, 1.0};
    CGGradientRef bgGrad = CGGradientCreateWithColorComponents(cs, bgColors, bgLocs, 3);
    CGContextDrawLinearGradient(cg, bgGrad,
                                CGPointMake(s * 0.5, CGRectGetMaxY(tile)),
                                CGPointMake(s * 0.5, CGRectGetMinY(tile)),
                                0);
    CGGradientRelease(bgGrad);

    // Subtle sanguine/crimson ambient glow behind portal mark
    CGPoint center = CGPointMake(s * 0.5, s * 0.5);
    CGFloat glowColors[] = {
        0.92, 0.12, 0.20, 0.34,
        0.52, 0.04, 0.11, 0.12,
        0.05, 0.02, 0.04, 0.0,
    };
    CGFloat glowLocs[] = {0.0, 0.45, 1.0};
    CGGradientRef glowGrad = CGGradientCreateWithColorComponents(cs, glowColors, glowLocs, 3);
    CGContextDrawRadialGradient(cg, glowGrad,
                                CGPointMake(center.x, center.y - s * 0.01), 0.0,
                                center, box * 0.52, 0);
    CGGradientRelease(glowGrad);

    // Subtle top specular liquid-glass sheen
    CGFloat sheenColors[] = {
        1.0, 1.0, 1.0, 0.11,
        1.0, 1.0, 1.0, 0.02,
        1.0, 1.0, 1.0, 0.0,
    };
    CGFloat sheenLocs[] = {0.0, 0.38, 1.0};
    CGGradientRef sheenGrad = CGGradientCreateWithColorComponents(cs, sheenColors, sheenLocs, 3);
    CGContextDrawLinearGradient(cg, sheenGrad,
                                CGPointMake(s * 0.5, CGRectGetMaxY(tile)),
                                CGPointMake(s * 0.5, CGRectGetMidY(tile)),
                                0);
    CGGradientRelease(sheenGrad);

    // Summon concentric portal rings + centered diamond spark
    // Outer ring (gentle crimson-white rim halo)
    CGFloat rOuter = box * 0.295;
    CGFloat lwOuter = s * 0.050;
    if (lwOuter < 1.3) lwOuter = 1.3;

    CGContextSaveGState(cg);
    if (size >= 64) {
        CGColorRef markGlow = CGColorCreate(cs, (CGFloat[]){1.0, 0.22, 0.28, 0.42});
        CGContextSetShadowWithColor(cg, CGSizeZero, s * 0.032, markGlow);
        CGColorRelease(markGlow);
    }
    CGContextSetLineWidth(cg, lwOuter);
    CGContextSetLineCap(cg, kCGLineCapRound);
    CGContextSetRGBStrokeColor(cg, 0.985, 0.985, 1.0, 0.96);
    // Open subtle aperture arc on top-right suggesting voice coming in and snapping forward
    CGContextAddArc(cg, center.x, center.y, rOuter, 0.58, M_PI * 2.0 - 0.10, 0);
    CGContextStrokePath(cg);
    CGContextRestoreGState(cg);

    // Inner ring
    CGFloat rInner = box * 0.175;
    CGFloat lwInner = s * 0.036;
    if (lwInner < 1.1) lwInner = 1.1;
    CGContextSetLineWidth(cg, lwInner);
    CGContextSetRGBStrokeColor(cg, 1.0, 0.96, 0.96, 0.78);
    CGContextAddEllipseInRect(cg, CGRectMake(center.x - rInner, center.y - rInner, rInner * 2.0, rInner * 2.0));
    CGContextStrokePath(cg);

    // Center 4-point crisp diamond spark
    CGFloat d = box * 0.082;
    CGFloat k = d * 0.34;
    CGMutablePathRef spark = CGPathCreateMutable();
    CGPathMoveToPoint(spark, NULL, center.x, center.y + d);
    CGPathAddQuadCurveToPoint(spark, NULL, center.x + k * 0.55, center.y + k * 0.55, center.x + d, center.y);
    CGPathAddQuadCurveToPoint(spark, NULL, center.x + k * 0.55, center.y - k * 0.55, center.x, center.y - d);
    CGPathAddQuadCurveToPoint(spark, NULL, center.x - k * 0.55, center.y - k * 0.55, center.x - d, center.y);
    CGPathAddQuadCurveToPoint(spark, NULL, center.x - k * 0.55, center.y + k * 0.55, center.x, center.y + d);
    CGPathCloseSubpath(spark);
    CGContextAddPath(cg, spark);
    CGContextSetRGBFillColor(cg, 1.0, 1.0, 1.0, 1.0);
    CGContextFillPath(cg);
    CGPathRelease(spark);

    // Delicate inner dot accents on top-right aperture indicating instant lock
    CGFloat dotR = s * 0.021;
    CGFloat dotAngle = 0.24;
    CGPoint dotPt = CGPointMake(center.x + cos(dotAngle) * rOuter, center.y + sin(dotAngle) * rOuter);
    CGContextSetRGBFillColor(cg, 1.0, 0.26, 0.30, 0.98);
    CGContextFillEllipseInRect(cg, CGRectMake(dotPt.x - dotR, dotPt.y - dotR, dotR * 2.0, dotR * 2.0));

    CGContextRestoreGState(cg);

    // Crisp rim border around tile
    CGFloat bw = s * 0.008;
    if (bw < 1.0) bw = 1.0;
    NSBezierPath *rim = [NSBezierPath bezierPathWithRoundedRect:CGRectInset(tile, bw * 0.5, bw * 0.5)
                                                        xRadius:corner - bw * 0.5
                                                        yRadius:corner - bw * 0.5];
    rim.lineWidth = bw;
    [[NSColor colorWithRed:1.0 green:1.0 blue:1.0 alpha:0.20] setStroke];
    [rim stroke];

    CGColorSpaceRelease(cs);
    [NSGraphicsContext restoreGraphicsState];
    return rep;
}

static BOOL write_png(int size, NSString *path) {
    NSBitmapImageRep *rep = render_icon(size);
    if (!rep) return NO;
    NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    return [png writeToFile:path atomically:YES];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 3) {
            fprintf(stderr, "usage: gen_icon <iconset_dir> <preview_1024.png>\n");
            return 1;
        }
        NSString *dir = [NSString stringWithUTF8String:argv[1]];
        NSString *preview = [NSString stringWithUTF8String:argv[2]];
        [NSFileManager.defaultManager createDirectoryAtPath:dir
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
        const struct { int px; const char *name; } specs[] = {
            {16,   "icon_16x16.png"},
            {32,   "icon_16x16@2x.png"},
            {32,   "icon_32x32.png"},
            {64,   "icon_32x32@2x.png"},
            {128,  "icon_128x128.png"},
            {256,  "icon_128x128@2x.png"},
            {256,  "icon_256x256.png"},
            {512,  "icon_256x256@2x.png"},
            {512,  "icon_512x512.png"},
            {1024, "icon_512x512@2x.png"},
        };
        for (size_t i = 0; i < sizeof(specs) / sizeof(specs[0]); i++) {
            NSString *p = [dir stringByAppendingPathComponent:[NSString stringWithUTF8String:specs[i].name]];
            if (!write_png(specs[i].px, p)) return 2;
        }
        if (!write_png(1024, preview)) return 3;
        return 0;
    }
}
