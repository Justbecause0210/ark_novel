import com.android.build.api.variant.LibraryAndroidComponentsExtension

allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}

// 只在调用方明确选择目标架构时约束 JNI 插件本身的 CMake 任务，避免过滤 APK 之前已编译其他 ABI。
project.findProperty("target-platform")?.toString()?.let { targets ->
    val abis = mapOf("android-arm" to "armeabi-v7a", "android-arm64" to "arm64-v8a", "android-x64" to "x86_64", "android-x86" to "x86")
    val selected = targets.split(",").map { abis[it.trim()] }
    if (selected.isNotEmpty() && selected.all { it != null }) {
        findProject(":jni")?.run {
            pluginManager.withPlugin("com.android.library") {
                extensions.getByType<LibraryAndroidComponentsExtension>().finalizeDsl { library ->
                    library.defaultConfig.ndk.abiFilters.addAll(selected.filterNotNull())
                }
            }
        }
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
