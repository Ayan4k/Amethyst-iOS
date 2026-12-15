import java.lang.reflect.Proxy;
import java.nio.file.*;
import java.util.*;
import net.fabricmc.api.EnvType;
import net.fabricmc.loader.impl.FabricLoaderImpl;
import net.fabricmc.loader.impl.discovery.*;
import net.fabricmc.loader.impl.game.GameProvider;
import net.fabricmc.loader.impl.launch.*;
import net.fabricmc.loader.impl.metadata.*;

// Supply only the launcher environment. Mod and nested-JAR discovery are real Fabric code.
public class FallbackCheck {
    static Path dir;
    static <T> T stub(Class<T> type) {
        return type.cast(Proxy.newProxyInstance(type.getClassLoader(),new Class[]{type},(o,m,args) ->
            switch (m.getName()) {
                case "getEnvironmentType" -> EnvType.CLIENT;
                case "getLaunchDirectory" -> dir;
                case "getBuiltinMods" -> List.of();
                case "isDevelopment" -> false;
                default -> throw new AssertionError(m);
            }));
    }
    static boolean discover() throws Exception {
        var scan = new ModDiscoverer(new VersionOverrides(),new DependencyOverrides(dir));
        scan.addCandidateFinder(new DirectoryModCandidateFinder(dir,false));
        var mods = scan.discoverMods(FabricLoaderImpl.INSTANCE,new HashMap<>());
        var ids = new HashSet<String>();
        for (var mod:mods) ids.add(mod.getId());
        assert ids.contains("fabric-api") && !ids.contains("fabric-language-kotlin");
        boolean active = ids.contains("touchcontroller");
        assert ids.contains("touchcontroller-26-4-fabric")==active;
        assert ids.contains("touchcontroller-common")==active;
        return active;
    }
    public static void main(String[] args) throws Exception {
        dir=Files.createDirectory(Path.of(args[0],"discovery"));
        FabricLauncherBase.setLauncher(stub(FabricLauncher.class));
        FabricLoaderImpl.INSTANCE.setGameProvider(stub(GameProvider.class));
        Files.copy(Path.of(args[1]),dir.resolve("api.jar"));
        Files.copy(Path.of(args[2]),dir.resolve("kotlin.jar"));
        System.setProperty("fabric.debug.disableModIds","fabric-language-kotlin");
        assert !discover();
        Files.copy(Path.of(args[3]),dir.resolve("touch.jar"));
        assert discover();
        System.setProperty("fabric.debug.disableModIds","fabric-language-kotlin,touchcontroller");
        assert !discover();
        System.setProperty("fabric.debug.disableModIds","fabric-language-kotlin");
        assert discover();
        System.out.println("Fabric discovery passed: absent, auto, original, auto again, existing disabled IDs preserved");
    }
}
