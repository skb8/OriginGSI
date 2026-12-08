import com.android.tools.smali.dexlib2.DexFileFactory;
import com.android.tools.smali.dexlib2.Opcode;
import com.android.tools.smali.dexlib2.builder.MutableMethodImplementation;
import com.android.tools.smali.dexlib2.builder.instruction.BuilderInstruction11n;
import com.android.tools.smali.dexlib2.builder.instruction.BuilderInstruction11x;
import com.android.tools.smali.dexlib2.builder.instruction.BuilderInstruction21c;
import com.android.tools.smali.dexlib2.builder.instruction.BuilderInstruction21t;
import com.android.tools.smali.dexlib2.builder.instruction.BuilderInstruction22c;
import com.android.tools.smali.dexlib2.builder.instruction.BuilderInstruction31c;
import com.android.tools.smali.dexlib2.builder.instruction.BuilderInstruction35c;
import com.android.tools.smali.dexlib2.iface.ClassDef;
import com.android.tools.smali.dexlib2.iface.Method;
import com.android.tools.smali.dexlib2.iface.instruction.ReferenceInstruction;
import com.android.tools.smali.dexlib2.iface.reference.MethodReference;
import com.android.tools.smali.dexlib2.immutable.ImmutableClassDef;
import com.android.tools.smali.dexlib2.immutable.ImmutableMethod;
import com.android.tools.smali.dexlib2.immutable.reference.ImmutableFieldReference;
import com.android.tools.smali.dexlib2.immutable.reference.ImmutableMethodReference;
import com.android.tools.smali.dexlib2.immutable.reference.ImmutableStringReference;
import com.android.tools.smali.dexlib2.immutable.reference.ImmutableTypeReference;
import com.android.tools.smali.dexlib2.writer.io.MemoryDataStore;
import com.android.tools.smali.dexlib2.writer.pool.DexPool;

import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.HexFormat;
import java.util.List;
import java.util.function.UnaryOperator;
import java.util.zip.ZipEntry;
import java.util.zip.ZipFile;
import java.util.zip.ZipOutputStream;

/** Keep the EvoX guest's SystemServer and APK scan consistent with its mounted APEXes. */
public final class PatchEvoxServices {
    private static final String STOCK_SHA =
            "84059b949e1eed9f485d19beb58a98ea0333b738c0d156168bd0742f0e3a7ecd";
    private static final String SYSTEM_SERVER = "Lcom/android/server/SystemServer;";
    private static final String APEX_MANAGER = "Lcom/android/server/pm/ApexManager$ApexManagerImpl;";
    private static final String ACTIVE_APEX = "Lcom/android/server/pm/ApexManager$ActiveApexInfo;";
    private static final String APEX_PARCEL = "Landroid/apex/ApexInfo;";
    private static final String APEX_INFO = "Lcom/android/server/pm/ApexSystemServiceInfo;";
    private static final String AVF_SERVICE = "com.android.system.virtualmachine.VirtualizationSystemService";
    private static final String TELEPHONY = "com.android.telephonycore";
    private static final String TELEPHONY_ARCHIVE = "/system/apex/com.android.telephonycore.apex";

    private static Method skipHostAvf(Method method) {
        var body = new MutableMethodImplementation(method.getImplementation());
        var instructions = body.getInstructions();
        int nextService = -1;
        int afterJarPath = -1;
        for (int i = 0; i < instructions.size(); i++) {
            if (!(instructions.get(i) instanceof ReferenceInstruction ref)
                    || !(ref.getReference() instanceof MethodReference call)) continue;
            if (call.getDefiningClass().equals("Ljava/util/Iterator;") && call.getName().equals("hasNext")) {
                nextService = i;
            }
            if (call.getDefiningClass().equals(APEX_INFO) && call.getName().equals("getJarPath")) {
                if (instructions.get(i + 1).getOpcode() != Opcode.MOVE_RESULT_OBJECT) {
                    throw new IllegalStateException("Unexpected getJarPath instruction");
                }
                afterJarPath = i + 2;
            }
        }
        if (nextService < 0 || afterJarPath <= nextService) {
            throw new IllegalStateException("Missing APEX service loop");
        }

        // v2 contains the service name. The original code overwrites v3 next.
        var next = body.newLabelForIndex(nextService);
        var equals = new ImmutableMethodReference("Ljava/lang/String;", "equals",
                List.of("Ljava/lang/Object;"), "Z");
        body.addInstruction(afterJarPath, new BuilderInstruction31c(Opcode.CONST_STRING_JUMBO, 3,
                new ImmutableStringReference(AVF_SERVICE)));
        body.addInstruction(afterJarPath + 1,
                new BuilderInstruction35c(Opcode.INVOKE_VIRTUAL, 2, 3, 2, 0, 0, 0, equals));
        body.addInstruction(afterJarPath + 2, new BuilderInstruction11x(Opcode.MOVE_RESULT, 3));
        body.addInstruction(afterJarPath + 3, new BuilderInstruction21t(Opcode.IF_NEZ, 3, next));

        return withCode(method, body);
    }

    private static BuilderInstruction31c string(int register, String value) {
        return new BuilderInstruction31c(Opcode.CONST_STRING_JUMBO, register, new ImmutableStringReference(value));
    }

    private static BuilderInstruction22c field(Opcode opcode, int value, int object,
                                                 String owner, String name, String type) {
        return new BuilderInstruction22c(opcode, value, object, new ImmutableFieldReference(owner, name, type));
    }

    private static BuilderInstruction35c call(Opcode opcode, String owner, String name,
                                                List<String> parameters, String type, int receiver, int argument) {
        return new BuilderInstruction35c(opcode, parameters.size() + 1, receiver, argument, 0, 0, 0,
                new ImmutableMethodReference(owner, name, parameters, type));
    }

    private static Method registerGuestTelephony(Method method) {
        var body = new MutableMethodImplementation(method.getImplementation());
        var instructions = body.getInstructions();
        int afterLoad = -1;
        int increment = -1;
        int afterTrace = -1;
        for (int i = 0; i < instructions.size(); i++) {
            var instruction = instructions.get(i);
            if (instruction.getOpcode() == Opcode.AGET_OBJECT) afterLoad = i + 1;
            if (instruction.getOpcode() == Opcode.ADD_INT_LIT8) increment = i;
            if (instruction instanceof ReferenceInstruction ref && ref.getReference() instanceof MethodReference call
                    && call.getName().equals("traceEnd")) afterTrace = i + 1;
        }
        if (afterLoad < 0 || increment <= afterLoad || afterTrace <= increment || body.getRegisterCount() != 8) {
            throw new IllegalStateException("Unexpected active APEX cache initialization");
        }

        var skipHost = body.newLabelForIndex(increment);
        // v4 is the host ApexInfo and v5-v6 are temporary. Keep the guest
        // module's record only, even when a newer host also advertises it.
        int i = afterTrace;
        body.addInstruction(i++, new BuilderInstruction21c(Opcode.NEW_INSTANCE, 2, new ImmutableTypeReference(APEX_PARCEL)));
        body.addInstruction(i++, call(Opcode.INVOKE_DIRECT, APEX_PARCEL, "<init>", List.of(), "V", 2, 0));
        body.addInstruction(i++, string(3, TELEPHONY));
        body.addInstruction(i++, field(Opcode.IPUT_OBJECT, 3, 2, APEX_PARCEL, "moduleName", "Ljava/lang/String;"));
        body.addInstruction(i++, string(3, TELEPHONY_ARCHIVE));
        body.addInstruction(i++, field(Opcode.IPUT_OBJECT, 3, 2, APEX_PARCEL, "modulePath", "Ljava/lang/String;"));
        body.addInstruction(i++, field(Opcode.IPUT_OBJECT, 3, 2, APEX_PARCEL, "preinstalledModulePath", "Ljava/lang/String;"));
        body.addInstruction(i++, new BuilderInstruction11n(Opcode.CONST_4, 3, 1));
        body.addInstruction(i++, field(Opcode.IPUT_BOOLEAN, 3, 2, APEX_PARCEL, "isFactory", "Z"));
        body.addInstruction(i++, new BuilderInstruction21c(Opcode.NEW_INSTANCE, 3, new ImmutableTypeReference(ACTIVE_APEX)));
        body.addInstruction(i++, call(Opcode.INVOKE_DIRECT, ACTIVE_APEX, "<init>", List.of(APEX_PARCEL), "V", 3, 2));
        body.addInstruction(i++, field(Opcode.IGET_OBJECT, 2, 7, APEX_MANAGER, "mActiveApexInfosCache", "Ljava/util/Set;"));
        body.addInstruction(i, call(Opcode.INVOKE_INTERFACE, "Ljava/util/Set;", "add",
                List.of("Ljava/lang/Object;"), "Z", 2, 3));

        body.addInstruction(afterLoad, field(Opcode.IGET_OBJECT, 5, 4, APEX_PARCEL, "moduleName", "Ljava/lang/String;"));
        body.addInstruction(afterLoad + 1, string(6, TELEPHONY));
        body.addInstruction(afterLoad + 2, call(Opcode.INVOKE_VIRTUAL, "Ljava/lang/String;", "equals",
                List.of("Ljava/lang/Object;"), "Z", 6, 5));
        body.addInstruction(afterLoad + 3, new BuilderInstruction11x(Opcode.MOVE_RESULT, 5));
        body.addInstruction(afterLoad + 4, new BuilderInstruction21t(Opcode.IF_NEZ, 5, skipHost));
        return withCode(method, body);
    }

    private static Method withCode(Method method, MutableMethodImplementation body) {
        return new ImmutableMethod(method.getDefiningClass(), method.getName(), method.getParameters(),
                method.getReturnType(), method.getAccessFlags(), method.getAnnotations(),
                method.getHiddenApiRestrictions(), body);
    }

    private static ClassDef patch(ClassDef cls, String target, UnaryOperator<Method> transform) {
        var methods = new ArrayList<Method>();
        int count = 0;
        for (Method method : cls.getVirtualMethods()) {
            if (method.getName().equals(target)) {
                methods.add(transform.apply(method));
                count++;
            } else {
                methods.add(method);
            }
        }
        if (count != 1) throw new IllegalStateException("Expected one " + target + " method");
        return new ImmutableClassDef(cls.getType(), cls.getAccessFlags(), cls.getSuperclass(),
                cls.getInterfaces(), cls.getSourceFile(), cls.getAnnotations(), cls.getStaticFields(),
                cls.getInstanceFields(), cls.getDirectMethods(), methods);
    }

    private static MemoryDataStore patchDex(com.android.tools.smali.dexlib2.iface.DexFile dex,
                                            String className, String method, UnaryOperator<Method> transform)
            throws Exception {
        var pool = new DexPool(dex.getOpcodes());
        boolean found = false;
        for (ClassDef cls : dex.getClasses()) {
            if (cls.getType().equals(className)) {
                pool.internClass(patch(cls, method, transform));
                found = true;
            } else {
                pool.internClass(cls);
            }
        }
        if (!found) throw new IllegalStateException("Missing class " + className);

        var patchedDex = new MemoryDataStore();
        pool.writeTo(patchedDex);
        return patchedDex;
    }

    public static void main(String[] args) throws Exception {
        if (args.length != 2) throw new IllegalArgumentException("Usage: PatchEvoxServices STOCK_JAR OUT_JAR");
        Path stock = Path.of(args[0]);
        var digest = MessageDigest.getInstance("SHA-256").digest(Files.readAllBytes(stock));
        if (!STOCK_SHA.equals(HexFormat.of().formatHex(digest))) {
            throw new IllegalArgumentException("Unexpected EvoX services.jar SHA-256");
        }
        var input = DexFileFactory.loadDexContainer(stock.toFile(), null);
        var serverDex = patchDex(input.getEntry("classes.dex").getDexFile(), SYSTEM_SERVER,
                "startApexServices", PatchEvoxServices::skipHostAvf);
        var apexDex = patchDex(input.getEntry("classes2.dex").getDexFile(), APEX_MANAGER,
                "getActiveApexInfos", PatchEvoxServices::registerGuestTelephony);
        try (var source = new ZipFile(stock.toFile());
             var output = new ZipOutputStream(Files.newOutputStream(Path.of(args[1]), StandardOpenOption.CREATE_NEW))) {
            var entries = source.entries();
            while (entries.hasMoreElements()) {
                ZipEntry entry = entries.nextElement();
                output.putNextEntry(new ZipEntry(entry.getName()));
                if (entry.getName().equals("classes.dex")) {
                    output.write(serverDex.getBuffer(), 0, serverDex.getSize());
                } else if (entry.getName().equals("classes2.dex")) {
                    output.write(apexDex.getBuffer(), 0, apexDex.getSize());
                } else {
                    try (var data = source.getInputStream(entry)) {
                        data.transferTo(output);
                    }
                }
                output.closeEntry();
            }
        } finally {
            serverDex.close();
            apexDex.close();
        }
    }
}
