# Keep source file and line numbers for R8 deobfuscation (let R8 emit r8-map-id-*).
-keepattributes SourceFile,LineNumberTable

# Preserve our package prefix so Sentry in_app_include matches release frames cleanly.
-keeppackagenames com.suyiiyii.live_record.**
