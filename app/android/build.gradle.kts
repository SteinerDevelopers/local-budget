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

// Written for plugins that declared no compileOptions and carried an old KGP on
// their buildscript classpath (receive_sharing_intent 1.8.1 pinned KGP 1.9.22):
// AGP floored their javac at 11 while Kotlin defaulted to the running JDK (21),
// and the KGP JVM-target validation failed (pipelines 44/46/47). That pair has no
// subject in the current tree — measured 2026-12-25 over the 100 packages job 25503
// (pipeline 1722) logged resolving: 17 ship an Android plugin, 12 ship a build file,
// and all 12 declare compileOptions. Each also sets its own Kotlin target where it
// sets one at all — JVM_17 for flutter_timezone 5.1.1:64, image_picker_android
// 0.8.13+26, in_app_purchase_android 0.5.5, receive_sharing_intent 1.9.0, share_plus
// 13.3.1:44 and url_launcher_android 6.3.35, JVM_17 by reflection for
// android_file_picker 2.4.1:81-84, and JVM_1_8 for workmanager_android 0.10.10 next
// to its own 1.8 compileOptions (:45-48, :54-57). The oldest KGP still declared
// anywhere in that set is flutter_timezone's 1.7.10, and it declares its targets too.
// The block stays: the shape it was written for is one dependency bump away and
// arrives with no other change, and the validation-mode line below only names a
// mismatch — it does not repair one. Best effort per module:
// KGP 2.x tasks follow their own compileDebugJavaWithJavac target through the
// lazy compilerOptions.jvmTarget provider; KGP 1.x tasks get kotlinOptions
// patched in doFirst (its getCompilerOptions DSL only arrived in KGP 2.0).
// kotlin.jvm.target.validation.mode=warning in gradle.properties is the
// backstop if neither reflection shape matches. No afterEvaluate — Flutter's
// evaluationDependsOn(":app") can evaluate projects before this block reaches
// them — and no AGP/KGP imports, since neither plugin is on this script's
// compile classpath.
fun javacLegacyNameFor(javac: JavaCompile?): String? =
    when (javac?.targetCompatibility) {
        "1.8" -> "1.8"
        "11" -> "11"
        "17" -> "17"
        "21" -> "21"
        else -> null
    }

fun alignViaCompilerOptions(task: Task): Boolean =
    runCatching {
        val loader = task.javaClass.classLoader
        val options = task.javaClass.getMethod("getCompilerOptions").invoke(task)
        val jvmTarget = options.javaClass.getMethod("getJvmTarget").invoke(options)
        val enumClass =
            Class.forName("org.jetbrains.kotlin.gradle.dsl.JvmTarget", false, loader)
        val current = jvmTarget.javaClass.getMethod("get").invoke(jvmTarget)
        val project = task.project
        val mapped =
            project.providers
                .provider {
                    val javac =
                        project.tasks.findByName("compileDebugJavaWithJavac") as? JavaCompile
                    javacLegacyNameFor(javac)
                        ?.let { name ->
                            val kotlinName =
                                if (name == "1.8") "JVM_1_8" else "JVM_$name"
                            enumClass.getMethod("valueOf", String::class.java).invoke(null, kotlinName)
                        }
                }.map { it ?: current }
        val providerClass = Class.forName("org.gradle.api.provider.Provider", false, loader)
        jvmTarget.javaClass.getMethod("set", providerClass).invoke(jvmTarget, mapped)
    }.isSuccess

fun alignKotlinJvmTarget(task: Task) {
    if (alignViaCompilerOptions(task)) return
    runCatching {
        val options = task.javaClass.getMethod("getKotlinOptions").invoke(task)
        val setter =
            options.javaClass.methods.first {
                it.name == "setJvmTarget" && it.parameterCount == 1
            }
        val project = task.project
        task.doFirst {
            runCatching {
                val javac =
                    project.tasks.findByName("compileDebugJavaWithJavac") as? JavaCompile
                javacLegacyNameFor(javac)?.let { setter.invoke(options, it) }
            }
        }
    }
}

subprojects {
    pluginManager.withPlugin("org.jetbrains.kotlin.android") {
        tasks.configureEach {
            val name = javaClass.simpleName
            if (name == "KotlinCompile" || name == "KotlinJvmCompile") {
                alignKotlinJvmTarget(this)
            }
        }
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
