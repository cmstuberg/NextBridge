#!/usr/bin/python
# icns-jp2.py SOURCE.png SIZE OUT.jp2
# The 256/512 icon sizes (ic08/ic09) are JPEG 2000. Leopard only reads their
# transparency when the alpha channel is *straight* (JP2 cdef type 1, as in Apple's own
# icons); ImageIO writes premultiplied alpha (type 2) from an ordinary bitmap, and 10.5
# then draws the icon on a black square. So scale the art, un-premultiply it, and encode
# from a straight-alpha CGImage. Runs with Leopard's /usr/bin/python (PyObjC); no
# WindowServer needed.
import sys
from AppKit import *
from Foundation import *
from Quartz import *

src, size, out = sys.argv[1], int(sys.argv[2]), sys.argv[3]
im = NSImage.alloc().initWithContentsOfFile_(src)
rep = NSBitmapImageRep.alloc().initWithBitmapDataPlanes_pixelsWide_pixelsHigh_bitsPerSample_samplesPerPixel_hasAlpha_isPlanar_colorSpaceName_bytesPerRow_bitsPerPixel_(
    None, size, size, 8, 4, True, False, NSDeviceRGBColorSpace, size * 4, 32)
NSGraphicsContext.saveGraphicsState()
ctx = NSGraphicsContext.graphicsContextWithBitmapImageRep_(rep)
NSGraphicsContext.setCurrentContext_(ctx)
ctx.setImageInterpolation_(NSImageInterpolationHigh)
im.drawInRect_fromRect_operation_fraction_(((0, 0), (size, size)), ((0, 0), (0, 0)), NSCompositeCopy, 1.0)
NSGraphicsContext.restoreGraphicsState()

# premultiplied RGBA -> straight RGBA (Python 2.5: no bytearray, use array)
from array import array
px = array('B', str(rep.bitmapData())[:size * size * 4])
if len(px) != size * size * 4:
    sys.exit("can't read the bitmap")
for i in xrange(0, len(px), 4):
    a = px[i + 3]
    if 0 < a < 255:
        px[i] = min(255, (px[i] * 255 + a // 2) // a)
        px[i + 1] = min(255, (px[i + 1] * 255 + a // 2) // a)
        px[i + 2] = min(255, (px[i + 2] * 255 + a // 2) // a)
data = NSData.dataWithBytes_length_(px.tostring(), len(px))
img = CGImageCreate(size, size, 8, 32, size * 4, CGColorSpaceCreateWithName(kCGColorSpaceGenericRGB),
                    kCGImageAlphaLast, CGDataProviderCreateWithCFData(data), None, False,
                    kCGRenderingIntentDefault)
dest = CGImageDestinationCreateWithURL(NSURL.fileURLWithPath_(out), "public.jpeg-2000", 1, None)
CGImageDestinationAddImage(dest, img, {kCGImageDestinationLossyCompressionQuality: 0.9})
if not CGImageDestinationFinalize(dest):
    sys.exit("JPEG 2000 encoding failed")
