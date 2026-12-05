// Deckhand's view inspector for Android apps.
//
// `cmd activity attach-agent <process> <this library>=<dex path>` makes a debuggable app load this library and call
// Agent_OnAttach in its own process. All it does is load the dex it was given with a DexClassLoader, over the app's own class
// loader, and call com.deckhand.inspector.Entry.start: the inspector itself is Java. No app code is touched, and nothing is
// installed in the app: it ends when the app's process does.
#include <android/log.h>
#include <jni.h>

#define TAG "DeckhandInspector"

static void report(JNIEnv* env, const char* what) {
    __android_log_print(ANDROID_LOG_ERROR, TAG, "%s failed", what);
    if (env->ExceptionCheck()) {
        env->ExceptionDescribe();
        env->ExceptionClear();
    }
}

extern "C" JNIEXPORT jint JNICALL Agent_OnAttach(JavaVM* vm, char* options, void*) {
    JNIEnv* env = nullptr;
    // options: <path of the dex>;<what Entry.start is given>
    if (vm->GetEnv(reinterpret_cast<void**>(&env), JNI_VERSION_1_6) != JNI_OK || !env || !options) return JNI_OK;
    char path[1024];
    int length = 0;
    while (options[length] && options[length] != ';' && length < (int) sizeof(path) - 1) {
        path[length] = options[length];
        length++;
    }
    path[length] = 0;
    const char* arguments = options[length] == ';' ? options + length + 1 : "";
    jstring dexPath = env->NewStringUTF(path);

    jclass loaderClass = env->FindClass("java/lang/ClassLoader");
    jmethodID getSystem = env->GetStaticMethodID(loaderClass, "getSystemClassLoader", "()Ljava/lang/ClassLoader;");
    jobject parent = env->CallStaticObjectMethod(loaderClass, getSystem);
    if (!parent) return report(env, "the app's class loader"), JNI_OK;

    jclass dexLoaderClass = env->FindClass("dalvik/system/DexClassLoader");
    jmethodID constructor = env->GetMethodID(dexLoaderClass, "<init>",
        "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/ClassLoader;)V");
    jobject loader = env->NewObject(dexLoaderClass, constructor, dexPath, (jstring) nullptr, (jstring) nullptr, parent);
    if (!loader) return report(env, "DexClassLoader"), JNI_OK;

    jmethodID loadClass = env->GetMethodID(loaderClass, "loadClass", "(Ljava/lang/String;)Ljava/lang/Class;");
    jclass entry = (jclass) env->CallObjectMethod(loader, loadClass, env->NewStringUTF("com.deckhand.inspector.Entry"));
    if (!entry) return report(env, "loading the inspector"), JNI_OK;
    jmethodID start = env->GetStaticMethodID(entry, "start", "(Ljava/lang/String;)V");
    if (!start) return report(env, "finding Entry.start"), JNI_OK;
    env->CallStaticVoidMethod(entry, start, env->NewStringUTF(arguments));
    if (env->ExceptionCheck()) report(env, "Entry.start");
    return JNI_OK;
}
