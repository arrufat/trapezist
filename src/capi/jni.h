/* The JNI headers jni.zig uses; android/bitmap.h only on Android */
#include <jni.h>
#ifdef __ANDROID__
#include <android/bitmap.h>
#endif
