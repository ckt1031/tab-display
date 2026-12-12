# JNI resolves these callbacks by name in jni.cpp. Keep native entry points used by Kotlin.
-keep class com.alexgwyn.tabdisplay.NativeBridge {
    public static void onSessionState(boolean, java.lang.String);
    public static java.lang.String[] decoderCandidates(boolean, int, int, int);
}
-keepclasseswithmembernames,includedescriptorclasses class * {
    native <methods>;
}
