// kk_kontext_test — Prewarm und Zwischentexturen des echten Render-Einstiegs (2026-12-23).
//
//  1. Während der Prewarm kompiliert, sind kuckuck_hybrid_setenv und das erste Bild nicht
//     hinter ihm eingesperrt. Früher hielt er g_render_lock über alle Kernel. Zeitunabhängig
//     geprüft: ein Bild und ein setenv werden fertig, WÄHREND der Prewarm noch läuft —
//     aussagekräftig nur kalt (Metal behält Kernel auf der Platte), warm nur auf Abstürze.
//  2. Bilder aus dem parallelen Betrieb sind gleich denen nach dem Prewarm.
//  3. c_lin/c_tmpx entstehen nur in Pfaden, die sie benutzen.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <time.h>
#include <stdatomic.h>
#include "kk_gpu_render.c"
#include "render_mtl.h"

static double jetzt(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9; }
static CVPixelBufferRef quelle(int w, int h, OSType pf) {
    CVPixelBufferRef pb = NULL;
    NSDictionary *at = @{ (id)kCVPixelBufferIOSurfacePropertiesKey: @{}, (id)kCVPixelBufferMetalCompatibilityKey: @YES };
    CVPixelBufferCreate(NULL, w, h, pf, (__bridge CFDictionaryRef)at, &pb);
    CVPixelBufferLockBaseAddress(pb, 0);
    bool zehn = pf == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
    for (int p = 0; p < 2; p++) {
        uint8_t *b = CVPixelBufferGetBaseAddressOfPlane(pb, p); size_t r = CVPixelBufferGetBytesPerRowOfPlane(pb, p);
        int n = w, zeilen = p ? h/2 : h;
        for (int y = 0; y < zeilen; y++) for (int x = 0; x < n; x++) {
            int v = p ? 90 + ((x/2*3 + y*(x&1 ? 5 : 1)) % 80) : 16 + ((x*x/37 + y*3 + ((x/16 ^ y/16)&1)*60) % 220);
            if (zehn) ((uint16_t *)(b + y*r))[x] = (uint16_t)((v*4 + (x&3)) << 6); else b[y*r + x] = (uint8_t)v;
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
    return pb;
}
static NSData *bild(void *ctx, id<MTLDevice> dev, CVPixelBufferRef pb, int ow, int oh, bool hdr) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:
        hdr ? MTLPixelFormatRGBA16Float : MTLPixelFormatBGRA8Unorm width:ow height:oh mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite; d.storageMode = MTLStorageModeShared;
    id<MTLTexture> t = [dev newTextureWithDescriptor:d];
    if (kuckuck_hybrid_render(ctx, pb, (__bridge void *)t) != 0) return nil;
    size_t bpr = (size_t)ow * (hdr ? 8 : 4);
    NSMutableData *m = [NSMutableData dataWithLength:bpr * oh];
    [t getBytes:m.mutableBytes bytesPerRow:bpr fromRegion:MTLRegionMake2D(0,0,ow,oh) mipmapLevel:0];
    return m;
}

int main(void) { @autoreleasepool {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    void *dp = (__bridge void *)dev; int fehler = 0;
    kuckuck_hybrid_setenv("KUCKUCK_GLSL_SHADER", "cas");
    CVPixelBufferRef hd = quelle(1920, 1080, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    CVPixelBufferRef sd = quelle(720, 576, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    CVPixelBufferRef hdr = quelle(1920, 1080, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);

    // 1. Prewarm nebenher
    void *a = kuckuck_hybrid_create(dp), *b = kuckuck_hybrid_create(dp);
    __block double prewarmMs = 0; __block _Atomic bool fertig = false;
    dispatch_semaphore_t los = dispatch_semaphore_create(0), ende = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        dispatch_semaphore_signal(los); double t = jetzt();
        kuckuck_hybrid_prewarm(a); prewarmMs = (jetzt()-t)*1000;
        fertig = true; dispatch_semaphore_signal(ende);
    });
    dispatch_semaphore_wait(los, DISPATCH_TIME_FOREVER); usleep(5000);
    // setenv laufend aus einem zweiten Thread (wie der Main-Thread der App): längste Wartezeit.
    __block double envMs = 0; dispatch_semaphore_t envEnde = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        do { double s = jetzt(); kuckuck_hybrid_setenv("KUCKUCK_TEST", "1");
             envMs = fmax(envMs, (jetzt()-s)*1000); usleep(1000); } while (!fertig);
        dispatch_semaphore_signal(envEnde);
    });
    double t = jetzt(); kuckuck_hybrid_prewarm(b); double zweiterMs = (jetzt()-t)*1000;
    t = jetzt(); NSData *frueh = bild(b, dev, hd, 2360, 1328, false);
    double bildMs = (jetzt()-t)*1000; bool liefNoch = !fertig;
    dispatch_semaphore_wait(ende, DISPATCH_TIME_FOREVER); dispatch_semaphore_wait(envEnde, DISPATCH_TIME_FOREVER);
    printf("Prewarm %.0f ms, dabei: setenv %.2f ms, zweiter Prewarm %.2f ms, erstes Bild %.0f ms (Prewarm lief noch: %s)\n",
           prewarmMs, envMs, zweiterMs, bildMs, liefNoch ? "ja" : "nein");
    if (prewarmMs > 500 && (envMs > prewarmMs/2 || zweiterMs > prewarmMs/2 || !liefNoch)) { puts("FEHLER: hinter dem Prewarm eingesperrt"); fehler++; }

    // 2. gleiches Bild danach
    NSData *spaet = bild(b, dev, hd, 2360, 1328, false);
    if (!frueh || ![frueh isEqual:spaet]) { puts("FEHLER: Bild waehrend/nach Prewarm verschieden"); fehler++; }

    // 3. Zwischentexturen je Pfad (frischer Kontext je Fall)
    struct { const char *n; CVPixelBufferRef q; int w, h; bool hdr, lin, tmpx; } f[] = {
        { "HD 1:1",          hd,  1920, 1080, false, false, false },
        { "HD skaliert",     hd,  2360, 1328, false, true,  true  },
        { "HD nur X",        hd,  2360, 1080, false, true,  false },
        { "HD nur Y",        hd,  1920, 1328, false, true,  false },
        { "SD EWA",          sd,  1440, 1080, false, true,  false },
        { "HDR",             hdr, 2360, 1328, true,  false, false },
    };
    for (int i = 0; i < (int)(sizeof f/sizeof *f); i++) {
        void *c = kuckuck_hybrid_create(dp);
        NSData *m = bild(c, dev, f[i].q, f[i].w, f[i].h, f[i].hdr);
        bool ok = m && !!c_lin == f[i].lin && !!c_tmpx == f[i].tmpx;
        printf("%-12s c_lin=%d c_tmpx=%d %s\n", f[i].n, !!c_lin, !!c_tmpx, ok ? "ok" : "FEHLER");
        if (!ok) fehler++;
        kuckuck_hybrid_destroy(c);
    }
    kuckuck_hybrid_destroy(a); kuckuck_hybrid_destroy(b);
    printf("kk_kontext_test: Prewarm ohne Render-Sperre, Zwischentexturen je Pfad  %s\n", fehler ? "FAIL" : "PASS");
    return fehler ? 1 : 0;
} }
