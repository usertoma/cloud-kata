~/qemu-build/build/qemu-system-x86_64 -accel help
tcgが出てくれば、ラッパースクリプトのexec先をこのバイナリに変更します。


sudo tee /opt/kata/bin/qemu-system-x86_64 > /dev/null << 'EOF'
#!/usr/bin/env bash
REAL_QEMU="/home/ec2-user/qemu-build/build/qemu-system-x86_64"
args=()
for arg in "$@"; do
  arg="${arg//accel=kvm/accel=tcg}"
  args+=("$arg")
done
exec "$REAL_QEMU" "${args[@]}"
EOF
sudo chmod +x /opt/kata/bin/qemu-system-x86_64
