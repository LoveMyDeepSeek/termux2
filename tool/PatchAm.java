import com.android.tools.smali.dexlib2.DexFileFactory;
import com.android.tools.smali.dexlib2.Opcode;
import com.android.tools.smali.dexlib2.Opcodes;
import com.android.tools.smali.dexlib2.iface.DexFile;
import com.android.tools.smali.dexlib2.iface.instruction.Instruction;
import com.android.tools.smali.dexlib2.iface.instruction.ReferenceInstruction;
import com.android.tools.smali.dexlib2.iface.instruction.formats.*;
import com.android.tools.smali.dexlib2.iface.reference.Reference;
import com.android.tools.smali.dexlib2.iface.reference.StringReference;
import com.android.tools.smali.dexlib2.iface.value.EncodedValue;
import com.android.tools.smali.dexlib2.iface.value.StringEncodedValue;
import com.android.tools.smali.dexlib2.immutable.instruction.*;
import com.android.tools.smali.dexlib2.immutable.reference.ImmutableStringReference;
import com.android.tools.smali.dexlib2.immutable.value.ImmutableStringEncodedValue;
import com.android.tools.smali.dexlib2.rewriter.*;

import java.io.File;

/**
 * am.apk helper: replace only the bare app package name "com.termux" with "org.termux".
 * Class descriptors (Lcom/termux/termuxam/**;) are left untouched because am.apk keeps
 * its own package, and the dex string pool is re-serialized so ordering stays valid.
 */
public class PatchAm {
    static final String OLD = "com.termux";
    static final String NEW = "org.termux";

    static String map(String v) {
        // keep the bundled helper's own package namespace intact
        if (v.startsWith("com.termux.termuxam") || v.contains("com/termux/termuxam")) {
            return v;
        }
        if (v.equals(OLD)) {
            return NEW;
        }
        return v;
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
        String nv = map(old);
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
        return null;
    }

    public static void main(String[] args) throws Exception {
        if (args.length < 2) {
            System.err.println("usage: PatchAm <in.dex> <out.dex>");
            System.exit(2);
        }
        File in = new File(args[0]);
        File out = new File(args[1]);
        DexFile dex = DexFileFactory.loadDexFile(in, Opcodes.getDefault());
        DexRewriter rewriter = new DexRewriter(new RewriterModule() {
            @Override
            public Rewriter<Instruction> getInstructionRewriter(final Rewriters r) {
                final InstructionRewriter base = new InstructionRewriter(r);
                return new Rewriter<Instruction>() {
                    @Override
                    public Instruction rewrite(Instruction insn) {
                        Instruction mapped = mapInstruction(insn);
                        return mapped != null ? mapped : base.rewrite(insn);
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
                            String nv = map(s);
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
        System.out.println("ok " + out.getName() + " " + out.length());
    }
}
