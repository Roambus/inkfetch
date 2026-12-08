allprojects {
    repositories {
        // GitHub Actions 的境外 runner 访问该镜像反复读超时；CI 优先官方源，
        // 本地构建仍优先国内镜像。仓库顺序只影响依赖解析，不改变应用产物。
        if (System.getenv("GITHUB_ACTIONS") != "true") {
            maven { url = uri("https://storage.flutter-io.cn/download.flutter.io") }
        }
        maven { url = uri("https://storage.googleapis.com/download.flutter.io") }
        maven { url = uri("https://maven.aliyun.com/repository/google") }
        maven { url = uri("https://maven.aliyun.com/repository/central") }
        maven { url = uri("https://mirrors.cloud.tencent.com/nexus/repository/maven-public/") }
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

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
