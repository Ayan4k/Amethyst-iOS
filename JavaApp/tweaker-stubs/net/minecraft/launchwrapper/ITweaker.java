package net.minecraft.launchwrapper;

import java.io.File;
import java.util.List;

/** Compile-time stub only; not shipped. Matches LaunchWrapper 1.12 ITweaker. */
public interface ITweaker {
    void acceptOptions(List<String> args, File gameDir, File assetsDir, String profile);
    void injectIntoClassLoader(LaunchClassLoader classLoader);
    String getLaunchTarget();
    String[] getLaunchArguments();
}
