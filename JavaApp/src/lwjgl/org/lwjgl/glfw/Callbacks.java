/*
 * Copyright LWJGL. All rights reserved.
 * License terms: https://www.lwjgl.org/license
 */
package org.lwjgl.glfw;

import org.lwjgl.system.*;

import static org.lwjgl.system.Checks.*;

/** Utility class for GLFW callbacks. */
public final class Callbacks {

    private Callbacks() {}

    /**
     * Resets all callbacks for the specified GLFW window to {@code NULL} and {@link Callback#free frees} all previously set callbacks.
     *
     * <p>This method resets only callbacks registered with a GLFW window. Non-window callbacks (registered with
     * {@link GLFW#glfwSetErrorCallback SetErrorCallback}, {@link GLFW#glfwSetMonitorCallback SetMonitorCallback}, etc.) must be reset and freed
     * separately.</p>
     *
     * <p>This method is not official GLFW API. It exists in LWJGL to simplify window callback cleanup.</p>
     *
     * @param window the GLFW window
     */
    public static void glfwFreeCallbacks(@NativeType("GLFWwindow *") long window) {
        if (Checks.CHECKS) {
            check(window);
        }

        // Do not discover the setters with GLFW.class.getMethods(): reflecting
        // over GLFW resolves every method signature, including the LWJGL 3.4
        // preedit/IME callback types that do not exist in the LWJGL 3.3.3 jar
        // used by Minecraft 1.12.2. That made Display.destroy() throw
        // NoClassDefFoundError: GLFWPreeditCandidateCallbackI on game exit, so
        // quitting 1.12.2 looked like a crash. Reset the window callbacks
        // explicitly instead; every type named here exists in both jars.
        GLFW.glfwSetCharCallback(window, null);
        GLFW.glfwSetCharModsCallback(window, null);
        GLFW.glfwSetCursorEnterCallback(window, null);
        GLFW.glfwSetCursorPosCallback(window, null);
        GLFW.glfwSetDropCallback(window, null);
        GLFW.glfwSetFramebufferSizeCallback(window, null);
        GLFW.glfwSetKeyCallback(window, null);
        GLFW.glfwSetMouseButtonCallback(window, null);
        GLFW.glfwSetScrollCallback(window, null);
        GLFW.glfwSetWindowCloseCallback(window, null);
        GLFW.glfwSetWindowContentScaleCallback(window, null);
        GLFW.glfwSetWindowFocusCallback(window, null);
        GLFW.glfwSetWindowIconifyCallback(window, null);
        GLFW.glfwSetWindowMaximizeCallback(window, null);
        GLFW.glfwSetWindowPosCallback(window, null);
        GLFW.glfwSetWindowRefreshCallback(window, null);
        GLFW.glfwSetWindowSizeCallback(window, null);

        // LWJGL 3.4 preedit/IME callbacks: clear the holders directly so this
        // class never names types that are absent from the 3.3.3 jar.
        GLFW.mGLFWPreeditCallback = null;
        GLFW.mGLFWIMEStatusCallback = null;
        GLFW.mGLFWPreeditCandidateCallback = null;
    }
}
