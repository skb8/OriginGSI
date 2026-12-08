import com.android.tools.smali.dexlib2.DexFileFactory;
import com.android.tools.smali.dexlib2.Opcodes;
import com.android.tools.smali.dexlib2.formatter.DexFormatter;
import com.android.tools.smali.dexlib2.iface.ClassDef;
import com.android.tools.smali.dexlib2.iface.Method;
import com.android.tools.smali.dexlib2.iface.MethodImplementation;
import com.android.tools.smali.dexlib2.immutable.ImmutableClassDef;
import com.android.tools.smali.dexlib2.immutable.ImmutableMethod;
import com.android.tools.smali.dexlib2.writer.io.FileDataStore;
import com.android.tools.smali.dexlib2.writer.pool.DexPool;

import java.nio.file.Files;
import java.nio.file.Path;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.HexFormat;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.zip.ZipEntry;
import java.util.zip.ZipFile;
import java.util.zip.ZipOutputStream;

/** Ports the LineageOS storage stub methods to a known guest framework. */
public final class PortGsiFramework {
    private static final Map<String, Integer> GUEST_SEGMENTS = Map.of(
            "9faf978e26b8a23ed8ab93e2d84ea139d39f7aadb6d0f69486a8c9bd17fcf6d2", 7,
            "9a3207545477fc57967c4e5cb3f4fa3d1cc2b35b98b781d1c6bc09abf4da5d6a", 6);
    private static final String DONOR_SHA =
            "f729ee88d8eb255eba8df689cbfb4d2e63a56de752841ff1778140cbf8999f05";
    private static final Set<String> TARGETS = Set.of(
            "Landroid/os/IInstalld$Stub;->asInterface(Landroid/os/IBinder;)Landroid/os/IInstalld;",
            "Landroid/os/IVold$Stub;->asInterface(Landroid/os/IBinder;)Landroid/os/IVold;",
            "Landroid/os/IInstalld$Default;->createAppDataBatched([Landroid/os/CreateAppDataArgs;)[Landroid/os/CreateAppDataResult;");
    private static final Set<String> CLASSES = Set.of(
            "Landroid/os/IInstalld$Stub;", "Landroid/os/IVold$Stub;", "Landroid/os/IInstalld$Default;");

    private static String sha256(Path file) throws Exception {
        var digest = MessageDigest.getInstance("SHA-256");
        try (var input = Files.newInputStream(file)) {
            var buffer = new byte[128 * 1024];
            for (int n; (n = input.read(buffer)) != -1; ) digest.update(buffer, 0, n);
        }
        return HexFormat.of().formatHex(digest.digest());
    }

    private static Map<String, MethodImplementation> extractDonor(Path donor) throws Exception {
        var bodies = new HashMap<String, MethodImplementation>();
        var archive = DexFileFactory.loadDexContainer(donor.toFile(), null);
        for (String name : archive.getDexEntryNames()) {
            for (ClassDef cls : archive.getEntry(name).getDexFile().getClasses()) {
                if (!CLASSES.contains(cls.getType())) continue;
                for (Method method : cls.getMethods()) {
                    String key = DexFormatter.INSTANCE.getMethodDescriptor(method);
                    if (TARGETS.contains(key) && method.getImplementation() != null
                            && bodies.put(key, method.getImplementation()) != null) {
                        throw new IllegalStateException("Duplicate donor method: " + key);
                    }
                }
            }
        }
        if (!bodies.keySet().equals(TARGETS)) {
            throw new IllegalStateException("Donor framework is missing a target method");
        }
        return bodies;
    }

    private static List<Method> rewriteMethods(Iterable<? extends Method> declared,
                                               Map<String, MethodImplementation> bodies,
                                               Set<String> changed) {
        var methods = new ArrayList<Method>();
        for (Method old : declared) {
            String key = DexFormatter.INSTANCE.getMethodDescriptor(old);
            MethodImplementation body = bodies.get(key);
            if (body == null) {
                methods.add(old);
                continue;
            }

            // Keep the guest method's declaration and metadata. Replace its code only.
            if (!changed.add(key)) throw new IllegalStateException("Duplicate target method: " + key);
            methods.add(new ImmutableMethod(old.getDefiningClass(), old.getName(), old.getParameters(),
                    old.getReturnType(), old.getAccessFlags(), old.getAnnotations(),
                    old.getHiddenApiRestrictions(), body));
            System.out.println("Patched " + key);
        }
        return methods;
    }

    private static ClassDef rewrite(ClassDef cls, Map<String, MethodImplementation> bodies,
                                    Set<String> changed) {
        if (!CLASSES.contains(cls.getType())) return cls;
        return new ImmutableClassDef(cls.getType(), cls.getAccessFlags(), cls.getSuperclass(),
                cls.getInterfaces(), cls.getSourceFile(), cls.getAnnotations(),
                cls.getStaticFields(), cls.getInstanceFields(),
                rewriteMethods(cls.getDirectMethods(), bodies, changed),
                rewriteMethods(cls.getVirtualMethods(), bodies, changed));
    }

    public static void main(String[] args) throws Exception {
        if (args.length != 4) {
            throw new IllegalArgumentException("Usage: PortGsiFramework GUEST_JAR DONOR_JAR WORK_DIR OUT_JAR");
        }
        Path guest = Path.of(args[0]);
        Path donor = Path.of(args[1]);
        Path work = Path.of(args[2]);
        Path output = Path.of(args[3]);
        if (Files.exists(output)) throw new IllegalArgumentException("Output already exists: " + output);

        Integer expectedSegments = GUEST_SEGMENTS.get(sha256(guest));
        if (expectedSegments == null || !DONOR_SHA.equals(sha256(donor))) {
            throw new IllegalArgumentException("Unexpected framework SHA-256");
        }
        Map<String, MethodImplementation> bodies = extractDonor(donor);
        var input = DexFileFactory.loadDexContainer(guest.toFile(), null);
        List<String> entries = input.getDexEntryNames();
        if (entries.size() != expectedSegments) throw new IllegalStateException("Unexpected guest DEX segment count");

        Files.createDirectories(work);
        var changed = new HashSet<String>();
        var dexFiles = new ArrayList<Path>();
        int i = 0;
        for (String name : entries) {
            var dex = input.getEntry(name).getDexFile();
            var outDex = new DexPool(Opcodes.forApi(34));
            for (ClassDef cls : dex.getClasses()) outDex.internClass(rewrite(cls, bodies, changed));
            String filename = i++ == 0 ? "classes.dex" : "classes" + i + ".dex";
            Path path = work.resolve(filename);
            var store = new FileDataStore(path.toFile());
            try {
                outDex.writeTo(store);
            } finally {
                store.close();
            }
            dexFiles.add(path);
            System.out.printf("%s -> %s (%d classes)%n", name, filename, dex.getClasses().size());
        }
        if (!changed.equals(TARGETS)) throw new IllegalStateException("Guest is missing a target method");

        try (var stock = new ZipFile(guest.toFile());
             var jar = new ZipOutputStream(Files.newOutputStream(output))) {
            for (Path dex : dexFiles) {
                jar.putNextEntry(new ZipEntry(dex.getFileName().toString()));
                Files.copy(dex, jar);
                jar.closeEntry();
            }
            var other = stock.entries();
            while (other.hasMoreElements()) {
                var old = other.nextElement();
                if (old.getName().matches("classes[0-9]*\\.dex")) continue;
                // The input is a system framework JAR. Skip stale JAR signing metadata.
                if (old.getName().matches("META-INF/[^/]+\\.(SF|RSA|DSA|EC)")) continue;
                var entry = new ZipEntry(old.getName());
                jar.putNextEntry(entry);
                try (var data = stock.getInputStream(old)) {
                    data.transferTo(jar);
                }
                jar.closeEntry();
            }
        }
    }
}
