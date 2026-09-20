#!/usr/bin/env bash

# Databricks devcontainer: user.bazelrc is gitignored (env-specific), so we
# (re)generate it here on devcontainer creation. It carries three things the
# build needs on a Databricks box that has no system gcc and reaches github.com
# over a MITM'd TLS path:
#   - build --config=clang            -> hermetic @toolchains_llvm (no system gcc)
#   - --repo_env=CARGO_BAZEL_ISOLATED / CARGO_HOME -> Rust crate_universe splice env
#   - startup trustStore               -> JVM trusts github.com for http_archive downloads
# Overwrite (not append) so re-running setup.sh never produces duplicate lines.
cat > user.bazelrc <<'EOF'
build --config=clang --repo_env=CARGO_BAZEL_ISOLATED=false --repo_env=CARGO_HOME=/workspaces/envoy/.cargo
startup --host_jvm_args=-Djavax.net.ssl.trustStore=/build/ssl/cacerts
startup --host_jvm_args=-Djavax.net.ssl.trustStorePassword=changeit
EOF

# Ideally we want this line so bazel doesn't pollute things outside of the devcontainer, but some of
# API tooling (proto_sync) depends on symlink like bazel-bin.
# TODO(lizan): Fix API tooling and enable this again
#echo "build --symlink_prefix=/" >> ~/.bazelrc

echo "BUILD_DIR=${BUILD_DIR} ENVOY_SRCDIR=${ENVOY_SRCDIR}"
sudo chown -R "$(id -u):$(id -g)" "${BUILD_DIR}"

# Ensure a JDK with keytool is available BEFORE any bazel fetch. The build image
# ships no JDK (bazel downloads one), but we need keytool to build the JVM
# truststore before pre_refresh_compdb runs -- and pre_refresh_compdb's github.com
# fetches need that truststore. apt uses the OS trust store (/etc/ssl/certs/...,
# which already trusts the Databricks CA), so this works without the JVM truststore.
if ! command -v keytool >/dev/null 2>&1; then
  # Databricks gates apt installs behind DATABRICKS_ALLOW_INSTALL=1; set it so this
  # works on any Databricks devcontainer, not just ones with the guard relaxed.
  sudo DATABRICKS_ALLOW_INSTALL=1 apt-get -y update >/dev/null 2>&1 || true
  sudo DATABRICKS_ALLOW_INSTALL=1 apt-get -y install --no-install-recommends openjdk-21-jdk-headless >/dev/null 2>&1 || \
    echo "WARNING: could not install openjdk; JVM truststore build may fail." >&2
fi

# Build the JVM truststore at /build/ssl/cacerts from the system CA bundle BEFORE
# pre_refresh_compdb, since pre_refresh_compdb fetches github.com archives over TLS
# and needs this truststore. The JVM trustStore must be a JKS/PKCS12 keystore (NOT
# the PEM bundle at /etc/ssl/certs/ca-certificates.crt), so we seed from a JDK's
# cacerts and import every cert in the system bundle (which includes the Databricks
# MITM CA). Idempotent: skip if /build/ssl/cacerts already exists.
if [[ ! -f /build/ssl/cacerts ]]; then
  KT="$(command -v keytool || find /build/bazel_root -path '*/remotejdk*/bin/keytool' -type f 2>/dev/null | head -1)"
  JDK_HOME="$(dirname "$(dirname "${KT}")")"
  if [[ -n "${KT}" ]] && [[ -f "${JDK_HOME}/lib/security/cacerts" ]]; then
    mkdir -p /build/ssl
    cp "${JDK_HOME}/lib/security/cacerts" /build/ssl/cacerts
    awk 'BEGIN{n=0} /BEGIN CERTIFICATE/{f="/tmp/sysca-"n".pem"} {print > f} /END CERTIFICATE/{n++}' \
      /etc/ssl/certs/ca-certificates.crt
    for c in /tmp/sysca-*.pem; do
      [[ -s "$c" ]] || continue
      "${KT}" -importcert -noprompt -storetype PKCS12 -keystore /build/ssl/cacerts \
        -storepass changeit -alias "sysca-$(basename "$c" .pem)" -file "$c" >/dev/null 2>&1 || true
    done
    rm -f /tmp/sysca-*.pem
    echo "Built JVM truststore at /build/ssl/cacerts from /etc/ssl/certs/ca-certificates.crt"
  else
    echo "WARNING: no keytool found; github.com http_archive downloads may fail over TLS." >&2
  fi
fi

# Ensure that toolchain is downloaded. (Runs AFTER the truststore exists so its
# github.com fetches succeed over TLS.)
./ci/do_ci.sh pre_refresh_compdb

sudo ln -sf "${BUILD_DIR}"/bazel_root/base-envoy-compdb/external/toolchains_llvm++llvm+llvm_toolchain/bin/{clang-format,clangd} /usr/local/bin/
