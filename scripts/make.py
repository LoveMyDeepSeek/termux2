"""End-to-end rebuild of the Termux2 (org.termux) APK.

Steps
-----
1. rewrite every dex with PatchDex   (com.termux -> org.termux, JNI-bound classes widened)
2. merge the rewritten dex with d8   (29 dex -> classes.dex + classes2.dex)
3. build.py assembles the APK        (manifest/arsc/res + bootstrap + dpkg wrapper)
4. rename the app label to Termux2   (resources.arsc string pool rebuild)
5. zipalign + apksigner

usage: python make.py [--skip-dex]
"""
import os
import shutil
import subprocess
import sys
import zipfile

_HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.environ.get("T2_ROOT") or os.path.dirname(_HERE)
WORK = os.environ.get("T2_WORK") or _HERE
OUT = os.environ.get("T2_OUTDIR") or os.path.join(ROOT, "out")
SRC = os.environ.get("T2_SRC") or os.path.join(OUT, "termux-base.apk")
ABI = os.environ.get("T2_ABI") or ""
SUFFIX = f"-{ABI}" if ABI else ""
# build.py / arsc_label.py / embed_payload.py / dpkg-wrapper.sh ship next to this script.
# WORK is where generated files (dex, merged, tool/out) go and may be elsewhere in CI.
SCRIPTS = _HERE
# The compiled rewriters live under <root>/tool/out. Locally that is the script directory;
# in CI javac writes to work/tool/out. Look in both places, preferring whichever exists.
def _tool_out():
    for base in (os.environ.get("T2_TOOL_OUT_ROOT"), SCRIPTS, WORK):
        if not base:
            continue
        out = os.path.join(base, "tool", "out") if not base.endswith("out") else base
        if os.path.isdir(out) and any(n.endswith(".class") for n in os.listdir(out)):
            return out
    return os.path.join(WORK, "tool", "out")


TOOL_OUT_ROOT = _tool_out()
DEXDIR = os.path.join(WORK, "dex")
DEXOUT = os.path.join(WORK, "dexout")
MERGED = os.path.join(WORK, "merged")

JAVA = os.environ.get("T2_JAVA") or "java"
D8 = os.environ.get("T2_D8_JAR") or "d8.jar"
EXT = os.environ.get("T2_SMALI_LIBS") or ""
BT = os.environ.get("T2_BUILD_TOOLS") or "build-tools"

# Classpath separator differs between Windows (;) and POSIX (:).
CPSEP = os.pathsep
# When T2_SMALI_LIBS points at a flat directory of jars (how the CI job fetches them), glob
# it; otherwise fall back to the nested Android-SDK layout used locally.
def _sibling_jars():
    if not EXT:
        return []
    if os.path.isdir(EXT):
        flat = sorted(
            os.path.join(EXT, n) for n in os.listdir(EXT) if n.endswith(".jar")
        )
        if flat:
            return flat
    nested = [
        os.path.join(EXT, "com", "android", "tools", "smali", "smali-dexlib2", "3.0.3",
                     "smali-dexlib2-3.0.3.jar"),
        os.path.join(EXT, "com", "android", "tools", "smali", "smali-util", "3.0.3",
                     "smali-util-3.0.3.jar"),
        os.path.join(EXT, "com", "google", "guava", "guava", "32.0.1-jre",
                     "guava-32.0.1-jre.jar"),
        os.path.join(EXT, "com", "google", "guava", "failureaccess", "1.0.1",
                     "failureaccess-1.0.1.jar"),
        os.path.join(EXT, "org", "jetbrains", "annotations", "23.0.0",
                     "annotations-23.0.0.jar"),
        os.path.join(EXT, "com", "google", "code", "findbugs", "jsr305", "3.0.2",
                     "jsr305-3.0.2.jar"),
    ]
    return [j for j in nested if os.path.exists(j)]


CP = CPSEP.join([TOOL_OUT_ROOT] + _sibling_jars())


def log(*a):
    print(*a, flush=True)


def step_dex():
    for d in (DEXDIR, DEXOUT):
        shutil.rmtree(d, ignore_errors=True)
        os.makedirs(d, exist_ok=True)
    z = zipfile.ZipFile(SRC)
    names = [n for n in z.namelist() if n.startswith("classes") and n.endswith(".dex")]
    log(f"[1] patching {len(names)} dex")
    fails = []
    for n in names:
        open(os.path.join(DEXDIR, n), "wb").write(z.read(n))
        r = subprocess.run([JAVA, "-Xmx2g", "-cp", CP, "PatchDex",
                            os.path.join(DEXDIR, n), os.path.join(DEXOUT, n)],
                           capture_output=True, text=True)
        if r.returncode != 0:
            fails.append(n)
    if fails:
        raise SystemExit("PatchDex failed: " + ", ".join(fails))
    log(f"[1] ok ({len(names)} dex)")

    shutil.rmtree(MERGED, ignore_errors=True)
    os.makedirs(MERGED, exist_ok=True)
    srcs = [os.path.join(DEXOUT, f) for f in sorted(os.listdir(DEXOUT))]
    log(f"[2] merging {len(srcs)} dex with d8")
    r = subprocess.run([JAVA, "-Xmx6g", "-cp", D8, "com.android.tools.r8.D8",
                        "--min-api", "28", "--no-desugaring", "--output", MERGED] + srcs,
                       capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit("d8 failed: " + r.stderr[:800])
    log("[2] ok -> " + ", ".join(os.listdir(MERGED)))


def step_assemble():
    log("[3] building APK")
    env = dict(os.environ)
    env["T2_ABI"] = ABI
    env["T2_SRC"] = SRC
    env["T2_WORK"] = WORK
    env["T2_SCRIPTS"] = SCRIPTS
    env["T2_OUTDIR"] = OUT
    env["T2_OUT"] = os.path.join(OUT, f"termux2-unsigned{SUFFIX}.apk")
    r = subprocess.run([sys.executable, os.path.join(SCRIPTS, "build.py")],
                       capture_output=True, text=True, env=env)
    for line in r.stdout.strip().splitlines():
        log("    " + line)
    if r.returncode != 0:
        raise SystemExit("build.py failed: " + r.stderr[:800])

    log("[4] label -> Termux2")
    unsigned = os.path.join(OUT, f"termux2-unsigned{SUFFIX}.apk")
    labeled = os.path.join(OUT, f"termux2-labeled{SUFFIX}.apk")
    r = subprocess.run([sys.executable, os.path.join(SCRIPTS, "arsc_label.py"),
                        unsigned, labeled, "125", "Termux2"],
                       capture_output=True, text=True)
    for line in r.stdout.strip().splitlines():
        log("    " + line)
    if r.returncode != 0:
        raise SystemExit("arsc_label failed: " + r.stderr[:800])
    return labeled


def _write_secret(value):
    """Write a secret to a 0600 temp file; return its path. The caller removes it."""
    import tempfile
    fd, path = tempfile.mkstemp(prefix="t2pass.", suffix=".txt")
    try:
        os.write(fd, value.encode("utf-8"))
    finally:
        os.close(fd)
    try:
        os.chmod(path, 0o600)
    except OSError:
        pass
    return path


def _scrub(text, secret):
    """Never let a password reach a log, even inside an error message."""
    if secret:
        for variant in (secret, repr(secret), "pass:" + secret):
            text = text.replace(variant, "***")
    return text


def step_sign(labeled):
    """zipalign + sign. Credentials come from the environment, never from the script.

    Signing keys must never live in a repository. Provide them at build time:
        T2_KEYSTORE   path to the .p12 / .jks
        T2_KEY_ALIAS  key alias inside it
        T2_KEY_PASS   password, "pass:<password>", "file:<path>" or "env:<VAR>"
        ANDROID_JAVA_HOME  optional JDK home for apksigner
    Omitting them is fine: the build then stops after producing an unsigned APK.
    """
    aligned = os.path.join(OUT, f"termux2-aligned{SUFFIX}.apk")
    zipalign = os.path.join(BT, "zipalign" + (".exe" if os.name == "nt" else ""))
    r = subprocess.run([zipalign, "-f", "-p", "4", labeled, aligned],
                       capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit("zipalign failed: " + r.stderr[:400])
    log(f"[5] zipalign: ok -> {aligned}")

    ks = os.environ.get("T2_KEYSTORE")
    alias = os.environ.get("T2_KEY_ALIAS", "release_key")
    kspass = os.environ.get("T2_KEY_PASS")
    if not ks or not kspass:
        log("[5] no T2_KEYSTORE / T2_KEY_PASS set -> leaving APK unsigned")
        return aligned

    # apksigner accepts pass:<literal>, file:<path>, env:<VAR> or stdin. Never pass the
    # password literally: when signing fails apksigner echoes the spec verbatim, which put
    # the keystore password into a public Actions log once. Always route it through a 0600
    # file and use file:<path>, which is not echoed.
    tmp_pass = None
    if kspass.startswith(("file:", "env:", "stdin")):
        pass_spec = kspass
        secret = None
    else:
        secret = kspass[len("pass:"):] if kspass.startswith("pass:") else kspass
        tmp_pass = _write_secret(secret)
        pass_spec = "file:" + tmp_pass

    signed = os.path.join(OUT, f"termux2-signed{SUFFIX}.apk")
    log("[5] signing")
    env = dict(os.environ)
    if "ANDROID_JAVA_HOME" in os.environ:
        env["JAVA_HOME"] = os.environ["ANDROID_JAVA_HOME"]
    apksigner = os.path.join(BT, "apksigner" + (".bat" if os.name == "nt" else ""))
    try:
        r = subprocess.run([apksigner, "sign",
                            "--ks", ks,
                            "--ks-key-alias", alias,
                            "--ks-pass", pass_spec,
                            "--v1-signing-enabled", "false",
                            "--v2-signing-enabled", "true",
                            "--v3-signing-enabled", "true",
                            "--out", signed, aligned],
                           capture_output=True, text=True, env=env)
    finally:
        if tmp_pass:
            try:
                os.remove(tmp_pass)
            except OSError:
                pass
    if r.returncode != 0:
        raise SystemExit("apksigner failed: " + _scrub(r.stdout + r.stderr, secret)[:600])
    log(f"[5] ok -> {signed} ({os.path.getsize(signed)} bytes)")
    return signed



if __name__ == "__main__":
    if "--skip-dex" not in sys.argv:
        step_dex()
    labeled = step_assemble()
    step_sign(labeled)
