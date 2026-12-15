#pragma once

#include <Foundation/Foundation.h>
#include "jni.h"

typedef jint JLI_Launch_func(int argc, const char ** argv, /* main argc, argc */
        int jargc, const char** jargv,          /* java args */
        int appclassc, const char** appclassv,  /* app classpath */
        const char* fullversion,                /* full version defined */
        const char* dotversion,                 /* dot version defined */
        const char* pname,                      /* program name */
        const char* lname,                      /* launcher name */
        jboolean javaargs,                      /* JAVA_ARGS */
        jboolean cpwildcard,                    /* classpath wildcard*/
        jboolean javaw,                         /* windows-only javaw */
        jint ergo                               /* ergonomics class policy */
);
JLI_Launch_func *pJLI_Launch;

int launchJVM(NSString *username, id launchTarget, int width, int height, int minVersion);

// Required Java major version from a jar's Main-Class, or 0 with an error.
int AMRequiredJavaVersionForJar(NSString *path, NSString **errorMessage);

// Required Java major version for a Minecraft version id, or 0 if unknown.
// Forge/NeoForge installer jars are compiled for Java 8 even when the game
// they install needs a much newer runtime for its processors, so the target
// Minecraft version, not the installer Main-Class, decides the floor.
int AMRequiredJavaVersionForMinecraftVersion(NSString *minecraftVersion);

// Run an installer jar with no AWT/Swing window (java.awt.headless=true),
// passing arguments to its main class.
int launchHeadlessInstallerJVM(NSString *jarPath, NSArray<NSString *> *arguments, int minVersion);
