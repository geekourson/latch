#!/bin/bash
#
# build-openvpn.sh — compile l'`openvpn` embarqué dans Latch (SPEC §16).
#
# Objectif : un binaire autonome, sans dépendance hors du système, pour monter
# un VPN sans rien installer. OpenSSL, LZO et LZ4 sont compilés ici et liés
# statiquement : les bibliothèques de Homebrew n'existent qu'en une
# architecture, et l'utilisateur n'a pas Homebrew.
#
# OpenVPN et LZO sont sous GPL-2.0. Latch, sous MIT, se contente de lancer
# `openvpn` comme exécutable séparé — de la simple agrégation. En revanche,
# **la release doit accompagner ce binaire de ses sources** : ce script écrit
# à côté du binaire les archives exactes, le script lui-même et leurs sommes
# de contrôle, que la CI attache à la release.
#
# Usage :
#   Scripts/build-openvpn.sh <répertoire-de-sortie> [arch…]
#
# Exemple :
#   Scripts/build-openvpn.sh build/openvpn arm64 x86_64
#
set -euo pipefail

OUTPUT_DIR="${1:?usage: build-openvpn.sh <répertoire-de-sortie> [arch…]}"
shift || true
ARCHS=("$@")
[ ${#ARCHS[@]} -eq 0 ] && ARCHS=("$(uname -m)")

# Versions figées, sommes vérifiées contre celles publiées par chaque projet.
# OpenVPN reste en 2.6 : la 2.7 lance par défaut un script DNS (`dns-updown`)
# dont Latch n'a pas étudié le comportement en root.
OPENVPN_VERSION="2.6.23"
OPENVPN_SHA256="4041c709162bec1325abf5aa8cf27a255cc477c634b15ee310411c701fc40a96"
# 3.5 : la branche LTS d'OpenSSL.
OPENSSL_VERSION="3.5.10"
OPENSSL_SHA256="809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03"
LZO_VERSION="2.10"
LZO_SHA256="c0f892943208266f9b6543b3ae308fab6284c5c90e627931446fb49b4221a072"
LZ4_VERSION="1.10.0"
LZ4_SHA256="537512904744b35e232912055ccf8ec66d768639ff3abe5788d90d792ec5f48b"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/latch-openvpn.XXXXXX")"
[ -n "${LATCH_KEEP_WORK:-}" ] || trap 'rm -rf "$WORK_DIR"' EXIT

mkdir -p "$OUTPUT_DIR"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"

# macOS 14 est la cible de Latch ; le binaire embarqué doit s'y exécuter.
MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
export MACOSX_DEPLOYMENT_TARGET

log() { printf '\033[1m==>\033[0m %s\n' "$*"; }

fetch() {
  local url="$1" file="$2" sha="$3"
  log "Téléchargement de $(basename "$file")"
  curl -fsSL "$url" -o "$file"
  echo "$sha  $file" | shasum -a 256 -c - >/dev/null \
    || { echo "somme de contrôle invalide pour $file" >&2; exit 1; }
}

SOURCES=(
  "openvpn-${OPENVPN_VERSION}.tar.gz"
  "openssl-${OPENSSL_VERSION}.tar.gz"
  "lzo-${LZO_VERSION}.tar.gz"
  "lz4-${LZ4_VERSION}.tar.gz"
)
fetch "https://github.com/OpenVPN/openvpn/releases/download/v${OPENVPN_VERSION}/openvpn-${OPENVPN_VERSION}.tar.gz" \
      "$WORK_DIR/${SOURCES[0]}" "$OPENVPN_SHA256"
fetch "https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VERSION}/openssl-${OPENSSL_VERSION}.tar.gz" \
      "$WORK_DIR/${SOURCES[1]}" "$OPENSSL_SHA256"
fetch "https://www.oberhumer.com/opensource/lzo/download/lzo-${LZO_VERSION}.tar.gz" \
      "$WORK_DIR/${SOURCES[2]}" "$LZO_SHA256"
fetch "https://github.com/lz4/lz4/releases/download/v${LZ4_VERSION}/lz4-${LZ4_VERSION}.tar.gz" \
      "$WORK_DIR/${SOURCES[3]}" "$LZ4_SHA256"

# Les sources exactes partent avec la release : c'est l'obligation GPLv2.
for source in "${SOURCES[@]}"; do cp "$WORK_DIR/$source" "$OUTPUT_DIR/$source"; done
cp "$0" "$OUTPUT_DIR/build-openvpn.sh"
# Le nom seul, jamais le chemin : la somme doit se vérifier ailleurs que sur
# le runner qui l'a écrite.
(cd "$OUTPUT_DIR" && shasum -a 256 "${SOURCES[@]}" > SHA256SUMS-openvpn)

JOBS="$(sysctl -n hw.ncpu)"
BUILT_SLICES=()

for arch in "${ARCHS[@]}"; do
  log "Compilation pour $arch"
  ARCH_DIR="$WORK_DIR/$arch"
  PREFIX="$ARCH_DIR/prefix"
  mkdir -p "$PREFIX/include" "$PREFIX/lib"
  for source in "${SOURCES[@]}"; do tar xzf "$WORK_DIR/$source" -C "$ARCH_DIR"; done
  FLAGS="-arch $arch -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET -O2"

  # --- OpenSSL ---------------------------------------------------------------
  # `--host` : sans lui, `configure` devine la plateforme de la machine qui
  # compile, et la tranche x86_64 se présenterait comme aarch64.
  case "$arch" in
    arm64) OPENSSL_TARGET=darwin64-arm64-cc; HOST=aarch64-apple-darwin ;;
    x86_64) OPENSSL_TARGET=darwin64-x86_64-cc; HOST=x86_64-apple-darwin ;;
    *) echo "architecture inconnue : $arch" >&2; exit 1 ;;
  esac
  (
    cd "$ARCH_DIR/openssl-${OPENSSL_VERSION}"
    ./Configure "$OPENSSL_TARGET" no-shared no-tests no-docs no-apps \
      --prefix="$PREFIX" --libdir=lib \
      "-mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET" >/dev/null
    make -j"$JOBS" build_libs >/dev/null
    make install_dev >/dev/null
  )

  # --- LZO -------------------------------------------------------------------
  (
    cd "$ARCH_DIR/lzo-${LZO_VERSION}"
    CFLAGS="$FLAGS" ./configure --host="$HOST" --prefix="$PREFIX" --disable-shared --enable-static \
      --disable-dependency-tracking >/dev/null
    make -j"$JOBS" >/dev/null
    make install >/dev/null
  )

  # --- LZ4 -------------------------------------------------------------------
  (
    cd "$ARCH_DIR/lz4-${LZ4_VERSION}/lib"
    make -j"$JOBS" liblz4.a CFLAGS="$FLAGS" >/dev/null
    cp liblz4.a "$PREFIX/lib/"
    cp lz4.h lz4hc.h lz4frame.h "$PREFIX/include/"
  )

  # --- OpenVPN ---------------------------------------------------------------
  # Pas de greffons : Latch refuse `plugin` dans les profils, et un binaire
  # qui ne sait pas en charger ne peut pas y être poussé.
  (
    cd "$ARCH_DIR/openvpn-${OPENVPN_VERSION}"
    # Les vérifications de `configure` ajoutent `-llz4` et `-llzo2` d'office :
    # il faut le dossier en `-L`. Il ne contient que les `.a`, ce sont donc
    # elles qui sont liées — la vérification des dépendances, plus bas, le
    # garantit.
    CFLAGS="$FLAGS" \
    LDFLAGS="-arch $arch -L$PREFIX/lib" \
    OPENSSL_CFLAGS="-I$PREFIX/include" \
    OPENSSL_LIBS="$PREFIX/lib/libssl.a $PREFIX/lib/libcrypto.a" \
    LZO_CFLAGS="-I$PREFIX/include" \
    LZO_LIBS="-L$PREFIX/lib -llzo2" \
    LZ4_CFLAGS="-I$PREFIX/include" \
    LZ4_LIBS="-L$PREFIX/lib -llz4" \
    ./configure --host="$HOST" --prefix="$ARCH_DIR/install" \
      --disable-dependency-tracking \
      --disable-plugins \
      --disable-plugin-auth-pam \
      --disable-plugin-down-root \
      --disable-unit-tests \
      --disable-pkcs11 >/dev/null
    make -j"$JOBS" >/dev/null
  )

  SLICE="$ARCH_DIR/openvpn"
  cp "$ARCH_DIR/openvpn-${OPENVPN_VERSION}/src/openvpn/openvpn" "$SLICE"
  strip -x "$SLICE"
  BUILT_SLICES+=("$SLICE")
done

log "Assemblage"
if [ ${#BUILT_SLICES[@]} -gt 1 ]; then
  lipo -create "${BUILT_SLICES[@]}" -output "$OUTPUT_DIR/openvpn"
else
  cp "${BUILT_SLICES[0]}" "$OUTPUT_DIR/openvpn"
fi
chmod 755 "$OUTPUT_DIR/openvpn"

log "Vérification des dépendances dynamiques"
# Un binaire embarqué ne doit dépendre que de bibliothèques du système.
if otool -L "$OUTPUT_DIR/openvpn" | tail -n +2 | grep -vE '^\s*/(usr/lib|System/Library)/' | grep -q .; then
  otool -L "$OUTPUT_DIR/openvpn" >&2
  echo "le binaire dépend de bibliothèques non systèmes" >&2
  exit 1
fi

otool -L "$OUTPUT_DIR/openvpn"
lipo -info "$OUTPUT_DIR/openvpn"
"$OUTPUT_DIR/openvpn" --version | head -1 || true
log "openvpn prêt : $OUTPUT_DIR/openvpn"
