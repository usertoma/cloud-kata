#!/usr/bin/env bash
# Kata Containers を QEMU TCGモード(KVM不要、ソフトウェアエミュレーション)で動かすための実験用スクリプト
# 前提: setup-kata-snp.sh 等で containerd + kata-static (/opt/kata) が導入済みであること
# 対象: Amazon Linux 2023 (ネストKVMが無効で /dev/kvm が使えない環境)
#
# 背景・詳細は sev-snp-kata-setup.md の「5. QEMU TCGモード(KVM不要)で動かしてみる」を参照。
# 結論: kata-static同梱QEMUはTCGをビルドに含まないため、TCG付きQEMUをソースからビルドする必要がある。
#
# 使い方:
#   ./setup-kata-tcg.sh build     # TCG有効QEMUをソースからビルド
#   ./setup-kata-tcg.sh enable    # ダミー/dev/kvm作成 + ラッパー設置 + TCG用config作成 + containerd登録
#   ./setup-kata-tcg.sh test      # テスト起動
#   ./setup-kata-tcg.sh restore   # ラッパーを元のkata-static QEMUに戻す
set -euo pipefail

QEMU_BUILD_DIR="${QEMU_BUILD_DIR:-${HOME}/qemu-build}"
# ルート(/)が狭いインスタンスでは QEMU_BUILD_DIR=/data/qemu-build ./setup-kata-tcg.sh build のように上書きすること
QEMU_VERSION="v9.2.0"
KATA_QEMU_BIN="/opt/kata/bin/qemu-system-x86_64"
KATA_QEMU_REAL="/opt/kata/bin/qemu-system-x86_64.real"
KATA_CONF_DIR="/opt/kata/share/defaults/kata-containers"
TCG_CONF="${KATA_CONF_DIR}/configuration-qemu-tcg.toml"
CONTAINERD_CONF="/etc/containerd/config.toml"
SANDBOX_NAME="kata-tcg-test"

cmd_build() {
  echo "==> ビルド依存を導入"
  sudo dnf groupinstall -y "Development Tools"
  sudo dnf install -y glib2-devel pixman-devel ninja-build python3 zlib-devel libfdt-devel

  if [ ! -d "${QEMU_BUILD_DIR}" ]; then
    git clone --branch "${QEMU_VERSION}" --depth 1 https://github.com/qemu/qemu.git "${QEMU_BUILD_DIR}"
  fi

  cd "${QEMU_BUILD_DIR}"
  ./configure --target-list=x86_64-softmmu --enable-kvm --enable-tcg
  make -j"$(nproc)"

  echo "==> ビルド完了。対応アクセラレータ:"
  "${QEMU_BUILD_DIR}/build/qemu-system-x86_64" -accel help
}

cmd_enable() {
  local real_qemu="${QEMU_BUILD_DIR}/build/qemu-system-x86_64"
  if [ ! -x "${real_qemu}" ]; then
    echo "自前ビルドQEMUが見つかりません。先に '$0 build' を実行してください: ${real_qemu}" >&2
    exit 1
  fi

  echo "==> [1/4] /dev/kvm が無ければダミーのキャラクタデバイスノードを作成(cgroupの存在チェック回避用)"
  if [ ! -e /dev/kvm ]; then
    sudo mknod /dev/kvm c 10 232
  fi
  sudo chmod 666 /dev/kvm

  echo "==> [2/4] /opt/kata/bin/qemu-system-x86_64 をラッパー化"
  if [ ! -f "${KATA_QEMU_REAL}" ]; then
    sudo mv "${KATA_QEMU_BIN}" "${KATA_QEMU_REAL}"
  fi
  sudo tee "${KATA_QEMU_BIN}" > /dev/null << EOF
#!/usr/bin/env bash
# kata-runtimeはamd64の-machineオプションに accel=kvm を、-cpuオプションに host を
# それぞれハードコードして渡してくる(qemu_arch_base.go: defaultCPUModel = "host")。
# どちらもconfigからは変更できないため、実行直前に強制置換してTCG有効ビルドのQEMUへ渡す。
REAL_QEMU="${real_qemu}"
args=()
prev=""
for arg in "\$@"; do
  orig="\$arg"
  arg="\${arg//accel=kvm/accel=tcg}"
  if [ "\$prev" = "-cpu" ]; then
    arg="\${arg/#host/qemu64}"
  fi
  args+=("\$arg")
  prev="\$orig"
done
exec "\${REAL_QEMU}" "\${args[@]}"
EOF
  sudo chmod +x "${KATA_QEMU_BIN}"

  echo "==> [3/4] TCG用configを作成"
  sudo cp "${KATA_CONF_DIR}/configuration-qemu.toml" "${TCG_CONF}"
  sudo sed -i 's/^machine_accelerators = .*/machine_accelerators = "accel=tcg"/' "${TCG_CONF}"

  echo "==> [4/4] containerdに kata-qemu-tcg ランタイムクラスを登録"
  if ! grep -q "kata-qemu-tcg" "${CONTAINERD_CONF}"; then
    sudo tee -a "${CONTAINERD_CONF}" > /dev/null << EOF

      [plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.kata-qemu-tcg]
        runtime_type = "io.containerd.kata.v2"
        privileged_without_host_devices = true
        pod_annotations = ["io.katacontainers.*"]
        [plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.kata-qemu-tcg.options]
          ConfigPath = "${TCG_CONF}"
EOF
  fi
  sudo systemctl restart containerd

  echo "==> 完了。テスト起動するには: $0 test"
}

cmd_test() {
  sudo ctr task rm -f "${SANDBOX_NAME}" 2>/dev/null || true
  sudo ctr container rm "${SANDBOX_NAME}" 2>/dev/null || true
  sudo rm -rf "/run/vc/vm/${SANDBOX_NAME}" "/run/vc/sbs/${SANDBOX_NAME}"

  sudo ctr image pull docker.io/library/busybox:latest

  echo "==> TCGは起動が大幅に遅いので、すぐに反応がなくても数十秒〜数分待つこと"
  sudo KATA_CONF_FILE="${TCG_CONF}" \
    ctr run --runtime io.containerd.kata.v2 -t docker.io/library/busybox:latest "${SANDBOX_NAME}" sh
}

cmd_restore() {
  echo "==> ラッパーを元のkata-static QEMUに戻す"
  if [ -f "${KATA_QEMU_REAL}" ]; then
    sudo rm -f "${KATA_QEMU_BIN}"
    sudo mv "${KATA_QEMU_REAL}" "${KATA_QEMU_BIN}"
    echo "復元完了: ${KATA_QEMU_BIN}"
  else
    echo "退避済みの ${KATA_QEMU_REAL} が見つかりません。すでに復元済みかもしれません。" >&2
  fi
}

case "${1:-}" in
  build)   cmd_build ;;
  enable)  cmd_enable ;;
  test)    cmd_test ;;
  restore) cmd_restore ;;
  *)
    echo "使い方: $0 {build|enable|test|restore}" >&2
    exit 1
    ;;
esac
