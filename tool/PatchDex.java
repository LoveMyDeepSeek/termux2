import com.android.tools.smali.dexlib2.AccessFlags;
import com.android.tools.smali.dexlib2.DexFileFactory;
import com.android.tools.smali.dexlib2.Opcode;
import com.android.tools.smali.dexlib2.Opcodes;
import com.android.tools.smali.dexlib2.iface.*;
import com.android.tools.smali.dexlib2.iface.instruction.Instruction;
import com.android.tools.smali.dexlib2.iface.instruction.ReferenceInstruction;
import com.android.tools.smali.dexlib2.iface.instruction.formats.Instruction20bc;
import com.android.tools.smali.dexlib2.iface.instruction.formats.Instruction21c;
import com.android.tools.smali.dexlib2.iface.instruction.formats.Instruction22c;
import com.android.tools.smali.dexlib2.iface.instruction.formats.Instruction31c;
import com.android.tools.smali.dexlib2.iface.instruction.formats.Instruction3rc;
import com.android.tools.smali.dexlib2.iface.instruction.formats.Instruction35c;
import com.android.tools.smali.dexlib2.immutable.instruction.ImmutableInstruction20bc;
import com.android.tools.smali.dexlib2.immutable.instruction.ImmutableInstruction21c;
import com.android.tools.smali.dexlib2.immutable.instruction.ImmutableInstruction22c;
import com.android.tools.smali.dexlib2.immutable.instruction.ImmutableInstruction31c;
import com.android.tools.smali.dexlib2.immutable.instruction.ImmutableInstruction35c;
import com.android.tools.smali.dexlib2.immutable.instruction.ImmutableInstruction3rc;
import com.android.tools.smali.dexlib2.iface.reference.Reference;
import com.android.tools.smali.dexlib2.iface.reference.StringReference;
import com.android.tools.smali.dexlib2.iface.value.EncodedValue;
import com.android.tools.smali.dexlib2.iface.value.StringEncodedValue;
import com.android.tools.smali.dexlib2.immutable.ImmutableClassDef;
import com.android.tools.smali.dexlib2.immutable.ImmutableMethod;
import com.android.tools.smali.dexlib2.immutable.ImmutableField;
import com.android.tools.smali.dexlib2.immutable.reference.ImmutableStringReference;
import com.android.tools.smali.dexlib2.immutable.value.ImmutableStringEncodedValue;
import com.android.tools.smali.dexlib2.rewriter.*;

import java.io.File;
import java.util.ArrayList;
import java.util.List;
import java.util.Set;

/**
 * com.termux -> org.termux.
 *
 * com.termux.terminal.JNI and com.termux.app.TermuxInstaller keep their original names because
 * libtermux.so exports Java_com_termux_terminal_JNI_* and libtermux-bootstrap.so exports
 * Java_com_termux_app_TermuxInstaller_getZip. Because the rest of the app moved to org.termux.*,
 * those two classes and all their members are widened to public so the cross-package calls that
 * used to be package-private keep working.
 */
public class PatchDex {
    static final String OLD_DOT = "com.termux", NEW_DOT = "org.termux";
    static final String OLD_SLASH = "com/termux", NEW_SLASH = "org/termux";

    static final String[] KEEP_TYPE_PREFIX = {
            "Lcom/termux/terminal/JNI",
            "Lcom/termux/app/TermuxInstaller",
    };

    static boolean keepType(String t) {
        for (String k : KEEP_TYPE_PREFIX) {
            if (t.equals(k + ";") || t.startsWith(k + "$") || t.startsWith(k + "/")) {
                return true;
            }
        }
        return false;
    }

    static boolean keepString(String s) {
        for (String k : KEEP_TYPE_PREFIX) {
            String d = k.substring(1).replace('/', '.');
            if (s.equals(d) || s.startsWith(d + ".") || s.startsWith(d + "$")) {
                return true;
            }
        }
        return false;
    }

    static String mapString(String v) {
        if (keepString(v)) {
            return v;
        }
        return v.replace(OLD_SLASH, NEW_SLASH).replace(OLD_DOT, NEW_DOT);
    }

    /** public + (keep existing) 閳?widens package-private members of the JNI-bound classes. */
    static int widen(int flags) {
        int f = flags;
        f &= ~AccessFlags.PRIVATE.getValue();
        f &= ~AccessFlags.PROTECTED.getValue();
        f |= AccessFlags.PUBLIC.getValue();
        return f;
    }

    static Instruction mapInstruction(Instruction insn) {
        if (!(insn instanceof ReferenceInstruction)) {
            return null;
        }
        Reference ref = ((ReferenceInstruction) insn).getReference();
        if (!(ref instanceof StringReference)) {
            return null;
        }
        String old = ((StringReference) ref).getString();
        String nv = mapString(old);
        if (nv.equals(old)) {
            return null;
        }
        ImmutableStringReference nr = new ImmutableStringReference(nv);
        Opcode op = insn.getOpcode();
        if (insn instanceof Instruction21c) {
            return new ImmutableInstruction21c(op, ((Instruction21c) insn).getRegisterA(), nr);
        }
        if (insn instanceof Instruction31c) {
            return new ImmutableInstruction31c(op, ((Instruction31c) insn).getRegisterA(), nr);
        }
        if (insn instanceof Instruction22c) {
            Instruction22c i = (Instruction22c) insn;
            return new ImmutableInstruction22c(op, i.getRegisterA(), i.getRegisterB(), nr);
        }
        if (insn instanceof Instruction35c) {
            Instruction35c i = (Instruction35c) insn;
            return new ImmutableInstruction35c(op, i.getRegisterCount(), i.getRegisterC(),
                    i.getRegisterD(), i.getRegisterE(), i.getRegisterF(), i.getRegisterG(), nr);
        }
        if (insn instanceof Instruction3rc) {
            Instruction3rc i = (Instruction3rc) insn;
            return new ImmutableInstruction3rc(op, i.getStartRegister(), i.getRegisterCount(), nr);
        }
        if (insn instanceof Instruction20bc) {
            Instruction20bc i = (Instruction20bc) insn;
            return new ImmutableInstruction20bc(op, i.getVerificationError(), nr);
        }
        throw new IllegalStateException("unsupported string-carrying format for " + op);
    }

    /** Rebuild the two JNI-bound classes with public visibility everywhere. */
    static ClassDef widenClass(ClassDef cd) {
        List<Method> methods = new ArrayList<>();
        for (Method m : cd.getMethods()) {
            methods.add(new ImmutableMethod(
                    m.getDefiningClass(), m.getName(), m.getParameters(), m.getReturnType(),
                    widen(m.getAccessFlags()), m.getAnnotations(), m.getHiddenApiRestrictions(),
                    m.getImplementation()));
        }
        List<Field> fields = new ArrayList<>();
        for (Field f : cd.getFields()) {
            fields.add(new ImmutableField(
                    f.getDefiningClass(), f.getName(), f.getType(), widen(f.getAccessFlags()),
                    f.getInitialValue(), f.getAnnotations(), f.getHiddenApiRestrictions()));
        }
        return new ImmutableClassDef(
                cd.getType(), widen(cd.getAccessFlags()), cd.getSuperclass(), cd.getInterfaces(),
                cd.getSourceFile(), cd.getAnnotations(), fields, methods);
    }

    public static void main(String[] args) throws Exception {
        if (args.length < 2) {
            System.err.println("usage: PatchDex <in.dex> <out.dex>");
            System.exit(2);
        }
        File in = new File(args[0]);
        File out = new File(args[1]);

        DexFile dex = DexFileFactory.loadDexFile(in, Opcodes.getDefault());
        DexRewriter rewriter = new DexRewriter(new RewriterModule() {
            @Override
            public Rewriter<String> getTypeRewriter(Rewriters r) {
                return new Rewriter<String>() {
                    @Override
                    public String rewrite(String t) {
                        return (t.contains(OLD_SLASH) && !keepType(t)) ? t.replace(OLD_SLASH, NEW_SLASH) : t;
                    }
                };
            }

            @Override
            public Rewriter<ClassDef> getClassDefRewriter(final Rewriters r) {
                final ClassDefRewriter base = new ClassDefRewriter(r);
                return new Rewriter<ClassDef>() {
                    @Override
                    public ClassDef rewrite(ClassDef cd) {
                        ClassDef rewritten = base.rewrite(cd);
                        if (keepType(cd.getType())) {
                            return widenClass(rewritten);
                        }
                        return rewritten;
                    }
                };
            }

            @Override
            public Rewriter<Instruction> getInstructionRewriter(final Rewriters r) {
                final InstructionRewriter base = new InstructionRewriter(r);
                return new Rewriter<Instruction>() {
                    @Override
                    public Instruction rewrite(Instruction insn) {
                        Instruction mapped = mapInstruction(insn);
                        if (mapped != null) {
                            return mapped;
                        }
                        return base.rewrite(insn);
                    }
                };
            }

            @Override
            public Rewriter<EncodedValue> getEncodedValueRewriter(final Rewriters r) {
                final EncodedValueRewriter base = new EncodedValueRewriter(r);
                return new Rewriter<EncodedValue>() {
                    @Override
                    public EncodedValue rewrite(EncodedValue v) {
                        if (v instanceof StringEncodedValue) {
                            String s = ((StringEncodedValue) v).getValue();
                            String nv = mapString(s);
                            if (!nv.equals(s)) {
                                return new ImmutableStringEncodedValue(nv);
                            }
                        }
                        return base.rewrite(v);
                    }
                };
            }
        });

        DexFile rewritten = rewriter.getDexFileRewriter().rewrite(dex);
        DexFileFactory.writeDexFile(out.getAbsolutePath(), rewritten);
        System.out.println("ok " + in.getName() + " -> " + out.getName() + " " + out.length());
    }
}
