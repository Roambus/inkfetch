# 保留 JNI 按类名与方法名回调的原生方法，避免 R8 裁剪后运行时崩溃。
-keepclasseswithmembernames class * {
    native <methods>;
}
