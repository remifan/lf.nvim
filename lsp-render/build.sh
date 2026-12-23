#!/usr/bin/env bash
# Add lf.nvim's diagram rendering (src/) to a Lingua Franca language server jar.
#
#   build.sh LSP_JAR LIB_DIR OUT_JAR
#
# LSP_JAR  upstream's lsp-<version>-all.jar
# LIB_DIR  a directory with KLighD's Piccolo jars of the same KLighD version
#          (de.cau.cs.kieler.klighd.piccolo-*.jar, edu.umd.cs.piccolo-*.jar):
#          the lib/ of upstream's lfd, built from the same release
# OUT_JAR  the jar to write: upstream's, with Piccolo, the extension, full
#          versions of three SWT data classes (replacing stand-ins without
#          fields), and the extension's server as the main class
set -euo pipefail

abs() { case $1 in /*) echo "$1" ;; *) echo "$PWD/$1" ;; esac; }
# (absolute: the script changes directory)
lsp_jar=$(abs "$1") lib_dir=$(abs "$2") out_jar=$(abs "$3")
here=$(cd "$(dirname "$0")" && pwd)
bin=${JAVA_HOME:+$JAVA_HOME/bin/}

piccolo=("$lib_dir"/de.cau.cs.kieler.klighd.piccolo-[0-9]*.jar "$lib_dir"/edu.umd.cs.piccolo-[0-9]*.jar)
for j in "${piccolo[@]}"; do
  [ -f "$j" ] || { echo "missing in $lib_dir: $j" >&2; exit 1; }
done
[ ${#piccolo[@]} -eq 2 ] || { echo "expected one KLighD Piccolo and one Piccolo jar in $lib_dir" >&2; exit 1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/classes" "$work/merge"

"${bin}javac" --release 17 -nowarn -encoding UTF-8 -d "$work/classes" \
  -cp "$lsp_jar:${piccolo[0]}:${piccolo[1]}" $(find "$here/src" -name '*.java')

# Piccolo's classes and service registrations (signatures and manifests left out)
for j in "${piccolo[@]}"; do
  (cd "$work/merge" && unzip -qo "$j")
done
rm -f "$work/merge/META-INF/MANIFEST.MF" "$work/merge"/META-INF/*.{SF,RSA,DSA,EC}
# A service file in both is merged, not replaced.
if [ -d "$work/merge/META-INF/services" ]; then
  for f in "$work/merge/META-INF/services"/*; do
    name=META-INF/services/$(basename "$f")
    { unzip -p "$lsp_jar" "$name" 2>/dev/null || true; echo; cat "$f"; } |
      sed 's/#.*//; s/[[:space:]]*$//' | grep -v '^$' | awk '!seen[$0]++' > "$f.merged"
    mv "$f.merged" "$f"
  done
fi

cp "$lsp_jar" "$out_jar"
# (--update replaces entries of the same name: the SWT stand-ins go)
"${bin}jar" --update --file "$out_jar" --main-class org.lflang.diagram.lsp.NvimDiagramServer \
  -C "$work/merge" . -C "$work/classes" .
echo "wrote $out_jar"
