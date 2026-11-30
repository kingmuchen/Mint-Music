allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

// 部分 Flutter 插件（如 wasm_run_flutter 0.1.x）尚未在自身
// android/build.gradle 中声明 namespace，AGP 8 会直接构建失败。
// 在工程层为所有未声明 namespace 的 Android library 补一个稳定值。
subprojects {
    plugins.withId("com.android.library") {
        extensions.configure<com.android.build.gradle.LibraryExtension> {
            if (namespace.isNullOrEmpty()) {
                namespace = if (project.name == "wasm_run_flutter") {
                    // 0.1.x 的 AndroidManifest 仍带 package 属性，必须与
                    // namespace 一致，否则 AGP 8 在 processDebugManifest 报错。
                    "com.example.wasm_run_flutter"
                } else {
                    "com.kingmc.mintmusic." +
                        project.name.replace(Regex("[^A-Za-z0-9_]"), "_")
                }
            }
        }
    }
    // wasm_run_flutter 0.1.x 在自身 build.gradle 里写死 NDK 21.4.7075529，
    // 必须在插件脚本求值完成后再覆盖，否则会被插件原值重新写回。
    afterEvaluate {
        if (plugins.hasPlugin("com.android.library")) {
            extensions.configure<com.android.build.gradle.LibraryExtension> {
                ndkVersion = "28.2.13676358"
                defaultConfig.minSdk = maxOf(defaultConfig.minSdk ?: 21, 21)
            }
        }
    }
}

val newBuildDir = rootProject.layout.buildDirectory.dir("../../build").get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    if (project.name == "app") {
        val newSubprojectBuildDir = newBuildDir.dir(project.name)
        project.layout.buildDirectory.value(newSubprojectBuildDir)
    }
}

subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
