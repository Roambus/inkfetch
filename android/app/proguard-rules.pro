# ONNX Runtime 的 Java 类会被 JNI 按类名与方法名回调。
# Release 构建启用 R8 后如果不保留这些类，模型加载或推理会触发 JNI 崩溃（闪退）。
-keep class ai.onnxruntime.** { *; }
-keepclasseswithmembernames class * {
    native <methods>;
}
