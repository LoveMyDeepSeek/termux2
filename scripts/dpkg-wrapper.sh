#!/data/data/org.termux/files/usr/bin/bash
# dpkg wrapper for the Termux2 (org.termux) instance.
#
# Official Termux packages are built for $PREFIX=/data/data/com.termux/files/usr and carry that
# absolute path inside data.tar, so dpkg cannot unpack them into a renamed app:
#   dpkg: unable to stat './data/data/com.termux': Permission denied
#
# For every .deb given to dpkg this wrapper rebuilds it with the payload moved to
# ./data/data/org.termux and the maintainer scripts rewritten to the same prefix. Both names
# are 11 bytes, so every path stays the same length and nothing else has to change.

P="/data/data/org.termux/files/usr"
DPKG_REAL="$P/bin/dpkg.real"
TAR="$P/bin/tar"
OLD="com.termux"
NEW="org.termux"
WORK="$P/tmp/debpatch"
SELF="$P/bin/dpkg"

export TMPDIR="$P/tmp"
mkdir -p "$WORK" 2>/dev/null

# Installing/upgrading the dpkg package overwrites $P/bin/dpkg with the official binary and
# silently kills this wrapper, after which every following upgrade fails again with
# "unable to stat './data/data/com.termux'". Re-install the wrapper right after the real dpkg
# does its work, so the rewrite layer survives dpkg upgrading itself.
restore_self() {
	# still our script? keep a spare copy around and leave it alone.
	if [ -f "$SELF" ] && [ "$(head -c 2 "$SELF" 2>/dev/null)" = "#!" ]; then
		[ -f "$P/bin/dpkg.wrapper" ] || cp -f "$SELF" "$P/bin/dpkg.wrapper" 2>/dev/null
		return 0
	fi
	# the package dropped its own binary in place: demote it, then put ourselves back.
	[ -f "$SELF" ] && mv -f "$SELF" "$P/bin/dpkg.real" 2>/dev/null

	local src="" tmp="$P/tmp/.dpkg-self.$$"
	if [ -f "$P/bin/dpkg.wrapper" ]; then
		src="$P/bin/dpkg.wrapper"
	else
		# last resort: decode the payload embedded at the end of this script
		[ -f "$0" ] && "$P/bin/awk" '
			/^#---BEGIN-WRAPPER-PAYLOAD---$/ { inblk = 1; next }
			/^#---END-WRAPPER-PAYLOAD---$/   { inblk = 0 }
			inblk && $0 !~ /^#/ { print }
		' "$0" 2>/dev/null | "$P/bin/base64" -d >"$tmp" 2>/dev/null
		[ -s "$tmp" ] && src="$tmp"
	fi
	[ -n "$src" ] || return 0
	cp -f "$src" "$SELF" 2>/dev/null || return 0
	chmod 700 "$SELF" 2>/dev/null
	cp -f "$SELF" "$P/bin/dpkg.wrapper" 2>/dev/null
	rm -f "$tmp" 2>/dev/null
	return 0
}

# Rewrite the hard-coded prefix inside every file of an unpacked package.
#
# Two separate problems, both caused by the old absolute prefix being baked into files:
#
#  * ELF binaries carry DT_RUNPATH=/data/data/com.termux/files/usr/lib. The loader reads
#    that straight out of the ELF, so an installed jq still searched the *original* app's
#    lib dir and died with:
#        CANNOT LINK EXECUTABLE "jq": library "libjq.so" not found
#  * scripts carry shebangs like #!/data/data/com.termux/files/usr/bin/sh, which fails with
#    "Permission denied" (ENOENT on the interpreter is reported that way) when run.
#
# Both prefixes are 11 bytes, so the string is replaced in place and no offsets shift.
rewrite_runpath() {
	local root="$1" f magic
	[ -d "$root" ] || return 0
	find "$root" -type f 2>/dev/null | while IFS= read -r f; do
		magic=$(head -c 4 "$f" 2>/dev/null | od -An -tx1 | tr -d ' \n')
		case "$magic" in
		7f454c46) ;;                       # ELF: RUNPATH and friends
		2321*) ;;                          # "#!" script: shebang
		*) continue ;;
		esac
	if grep -qa "/data/data/$OLD" "$f" 2>/dev/null; then
			sed -i "s|/data/data/$OLD|/data/data/$NEW|g" "$f" 2>/dev/null
		fi
	done
	return 0
}

# Absolute symlinks also hard-code the old prefix (e.g. bin/zipinfo -> /data/data/.../bin/unzip),
# which leaves a dangling link once the tree moves. Rewrite the target instead of the file.
rewrite_symlinks() {
	local root="$1" l t nt
	[ -d "$root" ] || return 0
	find "$root" -type l 2>/dev/null | while IFS= read -r l; do
		t=$(readlink "$l" 2>/dev/null) || continue
		case "$t" in
		/data/data/$OLD*)
			nt=$(printf '%s' "$t" | sed "s|^/data/data/$OLD|/data/data/$NEW|")
			ln -sfn "$nt" "$l" 2>/dev/null
			;;
		esac
	done
	return 0
}

# dpkg-deb insists maintainer scripts are executable (0555..0775).
fix_control_perms() {
	local debdir="$1" f
	[ -d "$debdir" ] || return 0
	for f in "$debdir"/*; do
		[ -f "$f" ] || continue
		case "$(basename "$f")" in
		control | md5sums | conffiles | triggers | shlibs | symbols) continue ;;
		esac
		chmod 755 "$f" 2>/dev/null
	done
	[ -f "$debdir/control" ] && chmod 644 "$debdir/control" 2>/dev/null
	[ -f "$debdir/md5sums" ] && chmod 644 "$debdir/md5sums" 2>/dev/null
	return 0
}

# Apps under /data/data live in an SELinux domain whose file labels carry categories
# (u:object_r:app_data_file:s0:c6,c257,c512,c768). dpkg writes the payload itself, so it
# normally inherits those categories from the parent dir -- but the files this wrapper
# rebuilds and any copy done outside dpkg can lose them, and then the dynamic loader is
# denied and reports a bogus "library ... not found". Re-apply the prefix dir's label.
fix_selinux_labels() {
	local target="$1" ctx f l
	[ -d "$target" ] || return 0
	ctx=$(ls -Zd "$target" 2>/dev/null | awk '{print $1}')
	case "$ctx" in
	*app_data_file*:c*) ;;
	*) return 0 ;;   # no categories available (e.g. running as shell) - nothing to copy
	esac
	# A time window is not reliable: unpacked payloads keep the mtimes stored in the .deb,
	# which can be months old (nano's docs are dated Oct), so -newermt skips them and the
	# files stay mislabelled. Sweep everything; it is metadata only and the find walk is
	# cheap next to an unpack.
	# ls -Z per file is too slow here (one process per entry, thousands of entries).
	# chcon on an already-correct file is a no-op that costs one syscall, so just apply it.
	find "$target" -type f -exec chcon "$ctx" {} + 2>/dev/null
	find "$target" -type l -exec chcon -h "$ctx" {} + 2>/dev/null
	return 0
}

rewrite_deb() {
	local src="$1" dir out

	# apt hands several .deb files to a single dpkg invocation and runs them through
	# separate $(...) subshells, so a shell counter cannot be shared. pid + nanosecond
	# timestamp + RANDOM is unique enough, and mktemp gives us a real exclusive dir.
	dir=$(mktemp -d "$WORK/deb.XXXXXXXX" 2>/dev/null) || dir="$WORK/deb.$$.$RANDOM$RANDOM"
	rm -rf "$dir"
	mkdir -p "$dir/root" || { printf '%s\n' "$src"; return 0; }

	if ! "$P/bin/dpkg-deb" -e "$src" "$dir/root/DEBIAN" >/dev/null 2>&1; then
		rm -rf "$dir"
		printf '%s\n' "$src"
		return 0
	fi

	local f
	for f in "$dir"/root/DEBIAN/*; do
		[ -f "$f" ] || continue
		if grep -q "/data/data/$OLD" "$f" 2>/dev/null; then
			sed -i "s|/data/data/$OLD|/data/data/$NEW|g" "$f"
		fi
	done
	# conffiles lists absolute paths that must match entries inside the rebuilt package.
	# If it keeps the old prefix while the payload moved to the new one, dpkg-deb -b fails
	# with "conffile ... does not appear in package" and the caller falls back to the raw
	# deb -- which then hits "unable to stat './data/data/com.termux'". Rewrite it too.
	if [ -f "$dir/root/DEBIAN/conffiles" ] &&
		grep -q "/data/data/$OLD" "$dir/root/DEBIAN/conffiles" 2>/dev/null; then
		sed -i "s|/data/data/$OLD|/data/data/$NEW|g" "$dir/root/DEBIAN/conffiles"
	fi
	# dpkg-deb -b rejects maintainer scripts that are not executable
	# ("bad permissions 644, must be >=0555"). Termux ships a few of them as 644
	# (coreutils, nano), so normalise the whole DEBIAN dir before rebuilding.
	fix_control_perms "$dir/root/DEBIAN"

	"$P/bin/dpkg-deb" --fsys-tarfile "$src" 2>/dev/null |
		"$TAR" -x -f - -C "$dir/root" \
			--transform "s|^\./data/data/$OLD|./data/data/$NEW|" 2>/dev/null
	if [ ! -d "$dir/root/data/data/$NEW" ]; then
		rm -rf "$dir"
		printf '%s\n' "$src"
		return 0
	fi
	rm -rf "$dir/root/data/data/$OLD"

	# Binaries carry an absolute DT_RUNPATH pointing at the old prefix
	# (/data/data/com.termux/files/usr/lib). Renaming the directory tree is not
	# enough: the loader reads RUNPATH straight out of the ELF, so every shipped
	# executable and .so must have that string rewritten in place. The two
	# prefixes are the same length, so no ELF offsets move.
	rewrite_runpath "$dir/root/data/data/$NEW"
	rewrite_symlinks "$dir/root/data/data/$NEW"

	out="$dir/patched.deb"
	if ! "$P/bin/dpkg-deb" --root-owner-group -b "$dir/root" "$out" >/dev/null 2>&1; then
		rm -rf "$dir"
		printf '%s\n' "$src"
		return 0
	fi
	chmod 600 "$out" 2>/dev/null
	printf '%s\n' "$out"
}

main() {
	local -a args=()
	local a rw f

	# Two shapes reach dpkg:
	#   dpkg -i a.deb b.deb            -> plain .deb arguments
	#   dpkg --unpack --recursive DIR  -> apt's batch form, no .deb argument at all
	# The second shape is why batch upgrades used to bypass the rewrite and die with
	# "unable to stat './data/data/com.termux'". Expand DIR into rewritten files.
	local want_dir_next=0
	local -a deb_files=()
	local -a head_args=()

	for a in "$@"; do
		case "$a" in
		--recursive | -R)
			want_dir_next=1
			continue
			;;
		esac
		if [ "$want_dir_next" = 1 ] && [ -d "$a" ]; then
			for f in "$a"/*.deb "$a"/*.udeb; do
				[ -f "$f" ] && deb_files+=("$f")
			done
			want_dir_next=0
			continue
		fi
		want_dir_next=0
		case "$a" in
		*.deb | *.udeb) deb_files+=("$a") ;;
		*) head_args+=("$a") ;;
		esac
	done

	# --recursive itself is dropped once its directory has been expanded
	if [ "${#deb_files[@]}" -gt 0 ] && [ "$want_dir_next" = 0 ]; then
		args=("${head_args[@]}")
		for a in "${deb_files[@]}"; do
			args+=("$(rewrite_deb "$a")")
		done
	else
		args=("$@")
	fi
	"$DPKG_REAL" "${args[@]}"
	local rc=$?
	restore_self
	# dpkg --unpack/--configure write files itself, which the wrapper cannot pre-rewrite, and
	# a mislabelled var/lib/dpkg/status makes the database unreadable under the app's SELinux
	# domain. Repair recently-touched entries unconditionally: metadata only, and the
	# -newermt window keeps it cheap.
	fix_selinux_labels "$P"
	exit $rc
}

main "$@"

#---BEGIN-WRAPPER-PAYLOAD---
# Base64 of this script WITHOUT this block. embed_payload.py regenerates it whenever the
# wrapper changes, so restore_self() can rebuild bin/dpkg even if dpkg.wrapper is gone.
IyEvZGF0YS9kYXRhL29yZy50ZXJtdXgvZmlsZXMvdXNyL2Jpbi9iYXNoCiMgZHBrZyB3cmFwcGVy
IGZvciB0aGUgVGVybXV4MiAob3JnLnRlcm11eCkgaW5zdGFuY2UuCiMKIyBPZmZpY2lhbCBUZXJt
dXggcGFja2FnZXMgYXJlIGJ1aWx0IGZvciAkUFJFRklYPS9kYXRhL2RhdGEvY29tLnRlcm11eC9m
aWxlcy91c3IgYW5kIGNhcnJ5IHRoYXQKIyBhYnNvbHV0ZSBwYXRoIGluc2lkZSBkYXRhLnRhciwg
c28gZHBrZyBjYW5ub3QgdW5wYWNrIHRoZW0gaW50byBhIHJlbmFtZWQgYXBwOgojICAgZHBrZzog
dW5hYmxlIHRvIHN0YXQgJy4vZGF0YS9kYXRhL2NvbS50ZXJtdXgnOiBQZXJtaXNzaW9uIGRlbmll
ZAojCiMgRm9yIGV2ZXJ5IC5kZWIgZ2l2ZW4gdG8gZHBrZyB0aGlzIHdyYXBwZXIgcmVidWlsZHMg
aXQgd2l0aCB0aGUgcGF5bG9hZCBtb3ZlZCB0bwojIC4vZGF0YS9kYXRhL29yZy50ZXJtdXggYW5k
IHRoZSBtYWludGFpbmVyIHNjcmlwdHMgcmV3cml0dGVuIHRvIHRoZSBzYW1lIHByZWZpeC4gQm90
aCBuYW1lcwojIGFyZSAxMSBieXRlcywgc28gZXZlcnkgcGF0aCBzdGF5cyB0aGUgc2FtZSBsZW5n
dGggYW5kIG5vdGhpbmcgZWxzZSBoYXMgdG8gY2hhbmdlLgoKUD0iL2RhdGEvZGF0YS9vcmcudGVy
bXV4L2ZpbGVzL3VzciIKRFBLR19SRUFMPSIkUC9iaW4vZHBrZy5yZWFsIgpUQVI9IiRQL2Jpbi90
YXIiCk9MRD0iY29tLnRlcm11eCIKTkVXPSJvcmcudGVybXV4IgpXT1JLPSIkUC90bXAvZGVicGF0
Y2giClNFTEY9IiRQL2Jpbi9kcGtnIgoKZXhwb3J0IFRNUERJUj0iJFAvdG1wIgpta2RpciAtcCAi
JFdPUksiIDI+L2Rldi9udWxsCgojIEluc3RhbGxpbmcvdXBncmFkaW5nIHRoZSBkcGtnIHBhY2th
Z2Ugb3ZlcndyaXRlcyAkUC9iaW4vZHBrZyB3aXRoIHRoZSBvZmZpY2lhbCBiaW5hcnkgYW5kCiMg
c2lsZW50bHkga2lsbHMgdGhpcyB3cmFwcGVyLCBhZnRlciB3aGljaCBldmVyeSBmb2xsb3dpbmcg
dXBncmFkZSBmYWlscyBhZ2FpbiB3aXRoCiMgInVuYWJsZSB0byBzdGF0ICcuL2RhdGEvZGF0YS9j
b20udGVybXV4JyIuIFJlLWluc3RhbGwgdGhlIHdyYXBwZXIgcmlnaHQgYWZ0ZXIgdGhlIHJlYWwg
ZHBrZwojIGRvZXMgaXRzIHdvcmssIHNvIHRoZSByZXdyaXRlIGxheWVyIHN1cnZpdmVzIGRwa2cg
dXBncmFkaW5nIGl0c2VsZi4KcmVzdG9yZV9zZWxmKCkgewoJIyBzdGlsbCBvdXIgc2NyaXB0PyBr
ZWVwIGEgc3BhcmUgY29weSBhcm91bmQgYW5kIGxlYXZlIGl0IGFsb25lLgoJaWYgWyAtZiAiJFNF
TEYiIF0gJiYgWyAiJChoZWFkIC1jIDIgIiRTRUxGIiAyPi9kZXYvbnVsbCkiID0gIiMhIiBdOyB0
aGVuCgkJWyAtZiAiJFAvYmluL2Rwa2cud3JhcHBlciIgXSB8fCBjcCAtZiAiJFNFTEYiICIkUC9i
aW4vZHBrZy53cmFwcGVyIiAyPi9kZXYvbnVsbAoJCXJldHVybiAwCglmaQoJIyB0aGUgcGFja2Fn
ZSBkcm9wcGVkIGl0cyBvd24gYmluYXJ5IGluIHBsYWNlOiBkZW1vdGUgaXQsIHRoZW4gcHV0IG91
cnNlbHZlcyBiYWNrLgoJWyAtZiAiJFNFTEYiIF0gJiYgbXYgLWYgIiRTRUxGIiAiJFAvYmluL2Rw
a2cucmVhbCIgMj4vZGV2L251bGwKCglsb2NhbCBzcmM9IiIgdG1wPSIkUC90bXAvLmRwa2ctc2Vs
Zi4kJCIKCWlmIFsgLWYgIiRQL2Jpbi9kcGtnLndyYXBwZXIiIF07IHRoZW4KCQlzcmM9IiRQL2Jp
bi9kcGtnLndyYXBwZXIiCgllbHNlCgkJIyBsYXN0IHJlc29ydDogZGVjb2RlIHRoZSBwYXlsb2Fk
IGVtYmVkZGVkIGF0IHRoZSBlbmQgb2YgdGhpcyBzY3JpcHQKCQlbIC1mICIkMCIgXSAmJiAiJFAv
YmluL2F3ayIgJwoJCQkvXiMtLS1CRUdJTi1XUkFQUEVSLVBBWUxPQUQtLS0kLyB7IGluYmxrID0g
MTsgbmV4dCB9CgkJCS9eIy0tLUVORC1XUkFQUEVSLVBBWUxPQUQtLS0kLyAgIHsgaW5ibGsgPSAw
IH0KCQkJaW5ibGsgJiYgJDAgIX4gL14jLyB7IHByaW50IH0KCQknICIkMCIgMj4vZGV2L251bGwg
fCAiJFAvYmluL2Jhc2U2NCIgLWQgPiIkdG1wIiAyPi9kZXYvbnVsbAoJCVsgLXMgIiR0bXAiIF0g
JiYgc3JjPSIkdG1wIgoJZmkKCVsgLW4gIiRzcmMiIF0gfHwgcmV0dXJuIDAKCWNwIC1mICIkc3Jj
IiAiJFNFTEYiIDI+L2Rldi9udWxsIHx8IHJldHVybiAwCgljaG1vZCA3MDAgIiRTRUxGIiAyPi9k
ZXYvbnVsbAoJY3AgLWYgIiRTRUxGIiAiJFAvYmluL2Rwa2cud3JhcHBlciIgMj4vZGV2L251bGwK
CXJtIC1mICIkdG1wIiAyPi9kZXYvbnVsbAoJcmV0dXJuIDAKfQoKIyBSZXdyaXRlIHRoZSBoYXJk
LWNvZGVkIHByZWZpeCBpbnNpZGUgZXZlcnkgZmlsZSBvZiBhbiB1bnBhY2tlZCBwYWNrYWdlLgoj
CiMgVHdvIHNlcGFyYXRlIHByb2JsZW1zLCBib3RoIGNhdXNlZCBieSB0aGUgb2xkIGFic29sdXRl
IHByZWZpeCBiZWluZyBiYWtlZCBpbnRvIGZpbGVzOgojCiMgICogRUxGIGJpbmFyaWVzIGNhcnJ5
IERUX1JVTlBBVEg9L2RhdGEvZGF0YS9jb20udGVybXV4L2ZpbGVzL3Vzci9saWIuIFRoZSBsb2Fk
ZXIgcmVhZHMKIyAgICB0aGF0IHN0cmFpZ2h0IG91dCBvZiB0aGUgRUxGLCBzbyBhbiBpbnN0YWxs
ZWQganEgc3RpbGwgc2VhcmNoZWQgdGhlICpvcmlnaW5hbCogYXBwJ3MKIyAgICBsaWIgZGlyIGFu
ZCBkaWVkIHdpdGg6CiMgICAgICAgIENBTk5PVCBMSU5LIEVYRUNVVEFCTEUgImpxIjogbGlicmFy
eSAibGlianEuc28iIG5vdCBmb3VuZAojICAqIHNjcmlwdHMgY2Fycnkgc2hlYmFuZ3MgbGlrZSAj
IS9kYXRhL2RhdGEvY29tLnRlcm11eC9maWxlcy91c3IvYmluL3NoLCB3aGljaCBmYWlscyB3aXRo
CiMgICAgIlBlcm1pc3Npb24gZGVuaWVkIiAoRU5PRU5UIG9uIHRoZSBpbnRlcnByZXRlciBpcyBy
ZXBvcnRlZCB0aGF0IHdheSkgd2hlbiBydW4uCiMKIyBCb3RoIHByZWZpeGVzIGFyZSAxMSBieXRl
cywgc28gdGhlIHN0cmluZyBpcyByZXBsYWNlZCBpbiBwbGFjZSBhbmQgbm8gb2Zmc2V0cyBzaGlm
dC4KcmV3cml0ZV9ydW5wYXRoKCkgewoJbG9jYWwgcm9vdD0iJDEiIGYgbWFnaWMKCVsgLWQgIiRy
b290IiBdIHx8IHJldHVybiAwCglmaW5kICIkcm9vdCIgLXR5cGUgZiAyPi9kZXYvbnVsbCB8IHdo
aWxlIElGUz0gcmVhZCAtciBmOyBkbwoJCW1hZ2ljPSQoaGVhZCAtYyA0ICIkZiIgMj4vZGV2L251
bGwgfCBvZCAtQW4gLXR4MSB8IHRyIC1kICcgXG4nKQoJCWNhc2UgIiRtYWdpYyIgaW4KCQk3ZjQ1
NGM0NikgOzsgICAgICAgICAgICAgICAgICAgICAgICMgRUxGOiBSVU5QQVRIIGFuZCBmcmllbmRz
CgkJMjMyMSopIDs7ICAgICAgICAgICAgICAgICAgICAgICAgICAjICIjISIgc2NyaXB0OiBzaGVi
YW5nCgkJKikgY29udGludWUgOzsKCQllc2FjCglpZiBncmVwIC1xYSAiL2RhdGEvZGF0YS8kT0xE
IiAiJGYiIDI+L2Rldi9udWxsOyB0aGVuCgkJCXNlZCAtaSAic3wvZGF0YS9kYXRhLyRPTER8L2Rh
dGEvZGF0YS8kTkVXfGciICIkZiIgMj4vZGV2L251bGwKCQlmaQoJZG9uZQoJcmV0dXJuIDAKfQoK
IyBBYnNvbHV0ZSBzeW1saW5rcyBhbHNvIGhhcmQtY29kZSB0aGUgb2xkIHByZWZpeCAoZS5nLiBi
aW4vemlwaW5mbyAtPiAvZGF0YS9kYXRhLy4uLi9iaW4vdW56aXApLAojIHdoaWNoIGxlYXZlcyBh
IGRhbmdsaW5nIGxpbmsgb25jZSB0aGUgdHJlZSBtb3Zlcy4gUmV3cml0ZSB0aGUgdGFyZ2V0IGlu
c3RlYWQgb2YgdGhlIGZpbGUuCnJld3JpdGVfc3ltbGlua3MoKSB7Cglsb2NhbCByb290PSIkMSIg
bCB0IG50CglbIC1kICIkcm9vdCIgXSB8fCByZXR1cm4gMAoJZmluZCAiJHJvb3QiIC10eXBlIGwg
Mj4vZGV2L251bGwgfCB3aGlsZSBJRlM9IHJlYWQgLXIgbDsgZG8KCQl0PSQocmVhZGxpbmsgIiRs
IiAyPi9kZXYvbnVsbCkgfHwgY29udGludWUKCQljYXNlICIkdCIgaW4KCQkvZGF0YS9kYXRhLyRP
TEQqKQoJCQludD0kKHByaW50ZiAnJXMnICIkdCIgfCBzZWQgInN8Xi9kYXRhL2RhdGEvJE9MRHwv
ZGF0YS9kYXRhLyRORVd8IikKCQkJbG4gLXNmbiAiJG50IiAiJGwiIDI+L2Rldi9udWxsCgkJCTs7
CgkJZXNhYwoJZG9uZQoJcmV0dXJuIDAKfQoKIyBkcGtnLWRlYiBpbnNpc3RzIG1haW50YWluZXIg
c2NyaXB0cyBhcmUgZXhlY3V0YWJsZSAoMDU1NS4uMDc3NSkuCmZpeF9jb250cm9sX3Blcm1zKCkg
ewoJbG9jYWwgZGViZGlyPSIkMSIgZgoJWyAtZCAiJGRlYmRpciIgXSB8fCByZXR1cm4gMAoJZm9y
IGYgaW4gIiRkZWJkaXIiLyo7IGRvCgkJWyAtZiAiJGYiIF0gfHwgY29udGludWUKCQljYXNlICIk
KGJhc2VuYW1lICIkZiIpIiBpbgoJCWNvbnRyb2wgfCBtZDVzdW1zIHwgY29uZmZpbGVzIHwgdHJp
Z2dlcnMgfCBzaGxpYnMgfCBzeW1ib2xzKSBjb250aW51ZSA7OwoJCWVzYWMKCQljaG1vZCA3NTUg
IiRmIiAyPi9kZXYvbnVsbAoJZG9uZQoJWyAtZiAiJGRlYmRpci9jb250cm9sIiBdICYmIGNobW9k
IDY0NCAiJGRlYmRpci9jb250cm9sIiAyPi9kZXYvbnVsbAoJWyAtZiAiJGRlYmRpci9tZDVzdW1z
IiBdICYmIGNobW9kIDY0NCAiJGRlYmRpci9tZDVzdW1zIiAyPi9kZXYvbnVsbAoJcmV0dXJuIDAK
fQoKIyBBcHBzIHVuZGVyIC9kYXRhL2RhdGEgbGl2ZSBpbiBhbiBTRUxpbnV4IGRvbWFpbiB3aG9z
ZSBmaWxlIGxhYmVscyBjYXJyeSBjYXRlZ29yaWVzCiMgKHU6b2JqZWN0X3I6YXBwX2RhdGFfZmls
ZTpzMDpjNixjMjU3LGM1MTIsYzc2OCkuIGRwa2cgd3JpdGVzIHRoZSBwYXlsb2FkIGl0c2VsZiwg
c28gaXQKIyBub3JtYWxseSBpbmhlcml0cyB0aG9zZSBjYXRlZ29yaWVzIGZyb20gdGhlIHBhcmVu
dCBkaXIgLS0gYnV0IHRoZSBmaWxlcyB0aGlzIHdyYXBwZXIKIyByZWJ1aWxkcyBhbmQgYW55IGNv
cHkgZG9uZSBvdXRzaWRlIGRwa2cgY2FuIGxvc2UgdGhlbSwgYW5kIHRoZW4gdGhlIGR5bmFtaWMg
bG9hZGVyIGlzCiMgZGVuaWVkIGFuZCByZXBvcnRzIGEgYm9ndXMgImxpYnJhcnkgLi4uIG5vdCBm
b3VuZCIuIFJlLWFwcGx5IHRoZSBwcmVmaXggZGlyJ3MgbGFiZWwuCmZpeF9zZWxpbnV4X2xhYmVs
cygpIHsKCWxvY2FsIHRhcmdldD0iJDEiIGN0eCBmIGwKCVsgLWQgIiR0YXJnZXQiIF0gfHwgcmV0
dXJuIDAKCWN0eD0kKGxzIC1aZCAiJHRhcmdldCIgMj4vZGV2L251bGwgfCBhd2sgJ3twcmludCAk
MX0nKQoJY2FzZSAiJGN0eCIgaW4KCSphcHBfZGF0YV9maWxlKjpjKikgOzsKCSopIHJldHVybiAw
IDs7ICAgIyBubyBjYXRlZ29yaWVzIGF2YWlsYWJsZSAoZS5nLiBydW5uaW5nIGFzIHNoZWxsKSAt
IG5vdGhpbmcgdG8gY29weQoJZXNhYwoJIyBBIHRpbWUgd2luZG93IGlzIG5vdCByZWxpYWJsZTog
dW5wYWNrZWQgcGF5bG9hZHMga2VlcCB0aGUgbXRpbWVzIHN0b3JlZCBpbiB0aGUgLmRlYiwKCSMg
d2hpY2ggY2FuIGJlIG1vbnRocyBvbGQgKG5hbm8ncyBkb2NzIGFyZSBkYXRlZCBPY3QpLCBzbyAt
bmV3ZXJtdCBza2lwcyB0aGVtIGFuZCB0aGUKCSMgZmlsZXMgc3RheSBtaXNsYWJlbGxlZC4gU3dl
ZXAgZXZlcnl0aGluZzsgaXQgaXMgbWV0YWRhdGEgb25seSBhbmQgdGhlIGZpbmQgd2FsayBpcwoJ
IyBjaGVhcCBuZXh0IHRvIGFuIHVucGFjay4KCSMgbHMgLVogcGVyIGZpbGUgaXMgdG9vIHNsb3cg
aGVyZSAob25lIHByb2Nlc3MgcGVyIGVudHJ5LCB0aG91c2FuZHMgb2YgZW50cmllcykuCgkjIGNo
Y29uIG9uIGFuIGFscmVhZHktY29ycmVjdCBmaWxlIGlzIGEgbm8tb3AgdGhhdCBjb3N0cyBvbmUg
c3lzY2FsbCwgc28ganVzdCBhcHBseSBpdC4KCWZpbmQgIiR0YXJnZXQiIC10eXBlIGYgLWV4ZWMg
Y2hjb24gIiRjdHgiIHt9ICsgMj4vZGV2L251bGwKCWZpbmQgIiR0YXJnZXQiIC10eXBlIGwgLWV4
ZWMgY2hjb24gLWggIiRjdHgiIHt9ICsgMj4vZGV2L251bGwKCXJldHVybiAwCn0KCnJld3JpdGVf
ZGViKCkgewoJbG9jYWwgc3JjPSIkMSIgZGlyIG91dAoKCSMgYXB0IGhhbmRzIHNldmVyYWwgLmRl
YiBmaWxlcyB0byBhIHNpbmdsZSBkcGtnIGludm9jYXRpb24gYW5kIHJ1bnMgdGhlbSB0aHJvdWdo
CgkjIHNlcGFyYXRlICQoLi4uKSBzdWJzaGVsbHMsIHNvIGEgc2hlbGwgY291bnRlciBjYW5ub3Qg
YmUgc2hhcmVkLiBwaWQgKyBuYW5vc2Vjb25kCgkjIHRpbWVzdGFtcCArIFJBTkRPTSBpcyB1bmlx
dWUgZW5vdWdoLCBhbmQgbWt0ZW1wIGdpdmVzIHVzIGEgcmVhbCBleGNsdXNpdmUgZGlyLgoJZGly
PSQobWt0ZW1wIC1kICIkV09SSy9kZWIuWFhYWFhYWFgiIDI+L2Rldi9udWxsKSB8fCBkaXI9IiRX
T1JLL2RlYi4kJC4kUkFORE9NJFJBTkRPTSIKCXJtIC1yZiAiJGRpciIKCW1rZGlyIC1wICIkZGly
L3Jvb3QiIHx8IHsgcHJpbnRmICclc1xuJyAiJHNyYyI7IHJldHVybiAwOyB9CgoJaWYgISAiJFAv
YmluL2Rwa2ctZGViIiAtZSAiJHNyYyIgIiRkaXIvcm9vdC9ERUJJQU4iID4vZGV2L251bGwgMj4m
MTsgdGhlbgoJCXJtIC1yZiAiJGRpciIKCQlwcmludGYgJyVzXG4nICIkc3JjIgoJCXJldHVybiAw
CglmaQoKCWxvY2FsIGYKCWZvciBmIGluICIkZGlyIi9yb290L0RFQklBTi8qOyBkbwoJCVsgLWYg
IiRmIiBdIHx8IGNvbnRpbnVlCgkJaWYgZ3JlcCAtcSAiL2RhdGEvZGF0YS8kT0xEIiAiJGYiIDI+
L2Rldi9udWxsOyB0aGVuCgkJCXNlZCAtaSAic3wvZGF0YS9kYXRhLyRPTER8L2RhdGEvZGF0YS8k
TkVXfGciICIkZiIKCQlmaQoJZG9uZQoJIyBjb25mZmlsZXMgbGlzdHMgYWJzb2x1dGUgcGF0aHMg
dGhhdCBtdXN0IG1hdGNoIGVudHJpZXMgaW5zaWRlIHRoZSByZWJ1aWx0IHBhY2thZ2UuCgkjIElm
IGl0IGtlZXBzIHRoZSBvbGQgcHJlZml4IHdoaWxlIHRoZSBwYXlsb2FkIG1vdmVkIHRvIHRoZSBu
ZXcgb25lLCBkcGtnLWRlYiAtYiBmYWlscwoJIyB3aXRoICJjb25mZmlsZSAuLi4gZG9lcyBub3Qg
YXBwZWFyIGluIHBhY2thZ2UiIGFuZCB0aGUgY2FsbGVyIGZhbGxzIGJhY2sgdG8gdGhlIHJhdwoJ
IyBkZWIgLS0gd2hpY2ggdGhlbiBoaXRzICJ1bmFibGUgdG8gc3RhdCAnLi9kYXRhL2RhdGEvY29t
LnRlcm11eCciLiBSZXdyaXRlIGl0IHRvby4KCWlmIFsgLWYgIiRkaXIvcm9vdC9ERUJJQU4vY29u
ZmZpbGVzIiBdICYmCgkJZ3JlcCAtcSAiL2RhdGEvZGF0YS8kT0xEIiAiJGRpci9yb290L0RFQklB
Ti9jb25mZmlsZXMiIDI+L2Rldi9udWxsOyB0aGVuCgkJc2VkIC1pICJzfC9kYXRhL2RhdGEvJE9M
RHwvZGF0YS9kYXRhLyRORVd8ZyIgIiRkaXIvcm9vdC9ERUJJQU4vY29uZmZpbGVzIgoJZmkKCSMg
ZHBrZy1kZWIgLWIgcmVqZWN0cyBtYWludGFpbmVyIHNjcmlwdHMgdGhhdCBhcmUgbm90IGV4ZWN1
dGFibGUKCSMgKCJiYWQgcGVybWlzc2lvbnMgNjQ0LCBtdXN0IGJlID49MDU1NSIpLiBUZXJtdXgg
c2hpcHMgYSBmZXcgb2YgdGhlbSBhcyA2NDQKCSMgKGNvcmV1dGlscywgbmFubyksIHNvIG5vcm1h
bGlzZSB0aGUgd2hvbGUgREVCSUFOIGRpciBiZWZvcmUgcmVidWlsZGluZy4KCWZpeF9jb250cm9s
X3Blcm1zICIkZGlyL3Jvb3QvREVCSUFOIgoKCSIkUC9iaW4vZHBrZy1kZWIiIC0tZnN5cy10YXJm
aWxlICIkc3JjIiAyPi9kZXYvbnVsbCB8CgkJIiRUQVIiIC14IC1mIC0gLUMgIiRkaXIvcm9vdCIg
XAoJCQktLXRyYW5zZm9ybSAic3xeXC4vZGF0YS9kYXRhLyRPTER8Li9kYXRhL2RhdGEvJE5FV3wi
IDI+L2Rldi9udWxsCglpZiBbICEgLWQgIiRkaXIvcm9vdC9kYXRhL2RhdGEvJE5FVyIgXTsgdGhl
bgoJCXJtIC1yZiAiJGRpciIKCQlwcmludGYgJyVzXG4nICIkc3JjIgoJCXJldHVybiAwCglmaQoJ
cm0gLXJmICIkZGlyL3Jvb3QvZGF0YS9kYXRhLyRPTEQiCgoJIyBCaW5hcmllcyBjYXJyeSBhbiBh
YnNvbHV0ZSBEVF9SVU5QQVRIIHBvaW50aW5nIGF0IHRoZSBvbGQgcHJlZml4CgkjICgvZGF0YS9k
YXRhL2NvbS50ZXJtdXgvZmlsZXMvdXNyL2xpYikuIFJlbmFtaW5nIHRoZSBkaXJlY3RvcnkgdHJl
ZSBpcyBub3QKCSMgZW5vdWdoOiB0aGUgbG9hZGVyIHJlYWRzIFJVTlBBVEggc3RyYWlnaHQgb3V0
IG9mIHRoZSBFTEYsIHNvIGV2ZXJ5IHNoaXBwZWQKCSMgZXhlY3V0YWJsZSBhbmQgLnNvIG11c3Qg
aGF2ZSB0aGF0IHN0cmluZyByZXdyaXR0ZW4gaW4gcGxhY2UuIFRoZSB0d28KCSMgcHJlZml4ZXMg
YXJlIHRoZSBzYW1lIGxlbmd0aCwgc28gbm8gRUxGIG9mZnNldHMgbW92ZS4KCXJld3JpdGVfcnVu
cGF0aCAiJGRpci9yb290L2RhdGEvZGF0YS8kTkVXIgoJcmV3cml0ZV9zeW1saW5rcyAiJGRpci9y
b290L2RhdGEvZGF0YS8kTkVXIgoKCW91dD0iJGRpci9wYXRjaGVkLmRlYiIKCWlmICEgIiRQL2Jp
bi9kcGtnLWRlYiIgLS1yb290LW93bmVyLWdyb3VwIC1iICIkZGlyL3Jvb3QiICIkb3V0IiA+L2Rl
di9udWxsIDI+JjE7IHRoZW4KCQlybSAtcmYgIiRkaXIiCgkJcHJpbnRmICclc1xuJyAiJHNyYyIK
CQlyZXR1cm4gMAoJZmkKCWNobW9kIDYwMCAiJG91dCIgMj4vZGV2L251bGwKCXByaW50ZiAnJXNc
bicgIiRvdXQiCn0KCm1haW4oKSB7Cglsb2NhbCAtYSBhcmdzPSgpCglsb2NhbCBhIHJ3IGYKCgkj
IFR3byBzaGFwZXMgcmVhY2ggZHBrZzoKCSMgICBkcGtnIC1pIGEuZGViIGIuZGViICAgICAgICAg
ICAgLT4gcGxhaW4gLmRlYiBhcmd1bWVudHMKCSMgICBkcGtnIC0tdW5wYWNrIC0tcmVjdXJzaXZl
IERJUiAgLT4gYXB0J3MgYmF0Y2ggZm9ybSwgbm8gLmRlYiBhcmd1bWVudCBhdCBhbGwKCSMgVGhl
IHNlY29uZCBzaGFwZSBpcyB3aHkgYmF0Y2ggdXBncmFkZXMgdXNlZCB0byBieXBhc3MgdGhlIHJl
d3JpdGUgYW5kIGRpZSB3aXRoCgkjICJ1bmFibGUgdG8gc3RhdCAnLi9kYXRhL2RhdGEvY29tLnRl
cm11eCciLiBFeHBhbmQgRElSIGludG8gcmV3cml0dGVuIGZpbGVzLgoJbG9jYWwgd2FudF9kaXJf
bmV4dD0wCglsb2NhbCAtYSBkZWJfZmlsZXM9KCkKCWxvY2FsIC1hIGhlYWRfYXJncz0oKQoKCWZv
ciBhIGluICIkQCI7IGRvCgkJY2FzZSAiJGEiIGluCgkJLS1yZWN1cnNpdmUgfCAtUikKCQkJd2Fu
dF9kaXJfbmV4dD0xCgkJCWNvbnRpbnVlCgkJCTs7CgkJZXNhYwoJCWlmIFsgIiR3YW50X2Rpcl9u
ZXh0IiA9IDEgXSAmJiBbIC1kICIkYSIgXTsgdGhlbgoJCQlmb3IgZiBpbiAiJGEiLyouZGViICIk
YSIvKi51ZGViOyBkbwoJCQkJWyAtZiAiJGYiIF0gJiYgZGViX2ZpbGVzKz0oIiRmIikKCQkJZG9u
ZQoJCQl3YW50X2Rpcl9uZXh0PTAKCQkJY29udGludWUKCQlmaQoJCXdhbnRfZGlyX25leHQ9MAoJ
CWNhc2UgIiRhIiBpbgoJCSouZGViIHwgKi51ZGViKSBkZWJfZmlsZXMrPSgiJGEiKSA7OwoJCSop
IGhlYWRfYXJncys9KCIkYSIpIDs7CgkJZXNhYwoJZG9uZQoKCSMgLS1yZWN1cnNpdmUgaXRzZWxm
IGlzIGRyb3BwZWQgb25jZSBpdHMgZGlyZWN0b3J5IGhhcyBiZWVuIGV4cGFuZGVkCglpZiBbICIk
eyNkZWJfZmlsZXNbQF19IiAtZ3QgMCBdICYmIFsgIiR3YW50X2Rpcl9uZXh0IiA9IDAgXTsgdGhl
bgoJCWFyZ3M9KCIke2hlYWRfYXJnc1tAXX0iKQoJCWZvciBhIGluICIke2RlYl9maWxlc1tAXX0i
OyBkbwoJCQlhcmdzKz0oIiQocmV3cml0ZV9kZWIgIiRhIikiKQoJCWRvbmUKCWVsc2UKCQlhcmdz
PSgiJEAiKQoJZmkKCSIkRFBLR19SRUFMIiAiJHthcmdzW0BdfSIKCWxvY2FsIHJjPSQ/CglyZXN0
b3JlX3NlbGYKCSMgZHBrZyAtLXVucGFjay8tLWNvbmZpZ3VyZSB3cml0ZSBmaWxlcyBpdHNlbGYs
IHdoaWNoIHRoZSB3cmFwcGVyIGNhbm5vdCBwcmUtcmV3cml0ZSwgYW5kCgkjIGEgbWlzbGFiZWxs
ZWQgdmFyL2xpYi9kcGtnL3N0YXR1cyBtYWtlcyB0aGUgZGF0YWJhc2UgdW5yZWFkYWJsZSB1bmRl
ciB0aGUgYXBwJ3MgU0VMaW51eAoJIyBkb21haW4uIFJlcGFpciByZWNlbnRseS10b3VjaGVkIGVu
dHJpZXMgdW5jb25kaXRpb25hbGx5OiBtZXRhZGF0YSBvbmx5LCBhbmQgdGhlCgkjIC1uZXdlcm10
IHdpbmRvdyBrZWVwcyBpdCBjaGVhcC4KCWZpeF9zZWxpbnV4X2xhYmVscyAiJFAiCglleGl0ICRy
Ywp9CgptYWluICIkQCIK
#---END-WRAPPER-PAYLOAD---
