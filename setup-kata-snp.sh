#!/usr/bin/env bash
# AWS SEV-SNP インスタンス上で attestation 検証 + Kata Containers (SNP対応) をセットアップする
# 対象: Amazon Linux 2023, AMD SEV-SNP対応EC2インスタンス
# 注意: 各ステップでエラーが出たら止めて確認すること(set -eで自動停止する)
set -euo pipefail

KATA_VERSION="3.31.0"
AMD_PRODUCT="Milan"   # インスタンスのAMD世代に応じて変更 (Milan/Genoa等は lscpu等で確認)
WORKDIR="${HOME}/snpguest"

echo "==> [1/4] SNPゲストとして認識されているか確認"
ls /dev/sev-guest
sudo dmesg | grep -i sev || true

echo "==> [2/4] snpguest をビルドして attestation を検証"
sudo dnf install -y perl-FindBin perl-IPC-Cmd perl-Pod-Html perl-core rust cargo git gcc openssl-devel zstd

if [ ! -d "${WORKDIR}" ]; then
  git clone https://github.com/virtee/snpguest "${WORKDIR}"
fi
cd "${WORKDIR}"
cargo build -r

sudo ./target/release/snpguest report report.bin request-data.txt --random
sudo ./target/release/snpguest certificates pem ./certs

sudo curl --proto '=https' --tlsv1.2 -sSf \
  "https://kdsintf.amd.com/vlek/v1/${AMD_PRODUCT}/cert_chain" -o ./certs/cert_chain.pem

sudo openssl verify -CAfile ./certs/cert_chain.pem ./certs/vlek.pem
./target/release/snpguest verify attestation ./certs report.bin

echo "==> [3/4] containerd と Kata Containers (静的tarball) を導入"
sudo dnf install -y containerd
sudo systemctl enable --now containerd

cd "${HOME}"
curl -fsSL -o kata-static.tar.zst \
  "https://github.com/kata-containers/kata-containers/releases/download/${KATA_VERSION}/kata-static-${KATA_VERSION}-amd64.tar.zst"
sudo tar --zstd -xvf kata-static.tar.zst -C /

echo "==> [4/4] containerd に kata-qemu-snp ランタイムを登録"
if [ ! -f /etc/containerd/config.toml ]; then
  containerd config default | sudo tee /etc/containerd/config.toml > /dev/null
fi

if ! grep -q "kata-qemu-snp" /etc/containerd/config.toml; then
  sudo tee -a /etc/containerd/config.toml > /dev/null << 'EOF'

      [plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.kata-qemu-snp]
        runtime_type = "io.containerd.kata.v2"
        privileged_without_host_devices = true
        pod_annotations = ["io.katacontainers.*"]
        [plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.kata-qemu-snp.options]
          ConfigPath = "/opt/kata/share/defaults/kata-containers/configuration-qemu-snp.toml"
EOF
fi

sudo mkdir -p /etc/systemd/system/containerd.service.d
sudo tee /etc/systemd/system/containerd.service.d/path.conf > /dev/null << 'EOF'
[Service]
Environment="PATH=/opt/kata/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin"
EOF

sudo systemctl daemon-reload
sudo systemctl restart containerd
sudo systemctl status containerd --no-pager

echo "==> セットアップ完了。テスト起動するには:"
echo "sudo ctr image pull docker.io/library/busybox:latest"
echo "sudo KATA_CONF_FILE=/opt/kata/share/defaults/kata-containers/configuration-qemu-snp.toml \\"
echo "  ctr run --runtime io.containerd.kata.v2 -t docker.io/library/busybox:latest kata-test sh"
