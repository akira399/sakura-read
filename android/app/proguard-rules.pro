# ---------------------------------------------------------------------------
# R8 / ProGuard 规则
#
# 内置本地小模型使用 Google LiteRT-LM (com.google.ai.edge.litertlm)，
# 内部依赖 LiteRT JNI、Gson 与 kotlin-reflect，需保留包内类与注解规则，
# 避免 release 混淆/裁剪后出现模型加载或序列化异常。
# ---------------------------------------------------------------------------
-dontwarn com.google.auto.value.**
-dontwarn com.google.protobuf.**
-dontwarn javax.annotation.**
-dontwarn com.google.errorprone.annotations.**

-keep class com.google.ai.edge.litertlm.** { *; }
-keep class com.google.ai.edge.litert.** { *; }
-keep class com.google.gson.** { *; }
-keep class kotlin.reflect.** { *; }
-keep class com.write4me.llama_flutter_android.** { *; }
-keep class kotlin.jvm.functions.Function1
-keepclassmembers class * implements kotlin.jvm.functions.Function1 {
    public java.lang.Object invoke(java.lang.Object);
}
-keepclasseswithmembernames class * {
    native <methods>;
}

# ---------------------------------------------------------------------------
# Native Legado 3.0 book source engine (Rhino JS reflection + parsers)
# ---------------------------------------------------------------------------
-dontwarn org.mozilla.javascript.**
-dontwarn org.jsoup.**
-dontwarn org.seimicrawler.xpath.**
-dontwarn com.jayway.jsonpath.**
-dontwarn net.minidev.json.**
-dontwarn cn.hutool.**
-dontwarn okhttp3.**
-dontwarn okio.**
-dontwarn org.slf4j.**
-dontwarn javax.script.**
-dontwarn java.beans.**

-keep class org.mozilla.javascript.** { *; }
-keep class org.jsoup.** { *; }
-keep class org.seimicrawler.xpath.** { *; }
-keep class com.jayway.jsonpath.** { *; }
-keep class net.minidev.json.** { *; }
-keep class cn.hutool.** { *; }
-keep class okhttp3.** { *; }
-keep class okio.** { *; }
-keep class javax.crypto.** { *; }
-keep class com.example.operit_flutter_project.legado.** { *; }
