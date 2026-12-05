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

    // Kotlin cannot serialize relative incremental-cache paths across Windows
    // drives. Let KGP read the project-level override when creating its tasks.
    val crossDriveWindowsPlugin =
        System.getProperty("os.name").startsWith("Windows", ignoreCase = true) &&
            projectDir.canonicalFile.toPath().root !=
                rootProject.projectDir.canonicalFile.toPath().root
    if (crossDriveWindowsPlugin) {
        extensions.extraProperties.set("kotlin.incremental", "false")
    }
}
subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
