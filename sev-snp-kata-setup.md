# AWS SEV-SNP + Kata Containers セットアップ手順

環境: AWS EC2 (SEV-SNP対応インスタンス), Amazon Linux 2023

## 1. SEV-SNP attestationの検証

```bash
# SNPゲストとして認識されているか確認
ls /dev/sev-guest
sudo dmesg | grep -i sev

# ビルド依存(perlモジュール不足の対策)
sudo dnf install -y perl-FindBin perl-IPC-Cmd perl-Pod-Html perl-core

# snpguestをビルド
git clone https://github.com/virtee/snpguest
cd snpguest
cargo build -r

# attestationレポートを生成
sudo ./target/release/snpguest report report.bin request-data.txt --random

# ファームウェアにキャッシュされた証明書を取得(AWSはVLEK方式)
sudo ./target/release/snpguest certificates pem ./certs
# → ./certs/vlek.pem のみ生成される(AWSはVCEKではなくVLEKを使うため)

# AMDのVLEK用Root of Trust証明書チェーンを取得
sudo curl --proto '=https' --tlsv1.2 -sSf \
  https://kdsintf.amd.com/vlek/v1/Milan/cert_chain -o ./certs/cert_chain.pem

# VLEK証明書がAMD Rootから正当に発行されているか検証
sudo openssl verify -CAfile ./certs/cert_chain.pem ./certs/vlek.pem
# → vlek.pem: OK

# attestationレポートがそのVLEKで署名されているか検証
./target/release/snpguest verify attestation ./certs report.bin
# → VEK signed the Attestation Report!
```

**ポイント**:
- AWSはAMD標準のVCEK方式ではなく、クラウドプロバイダ発行のVLEK方式を使う
- そのため`snpguest certificates`(PSPキャッシュ取得)では`vlek.pem`しか取れず、`snpguest verify certs`(VCEK用)は使えない
- AMD公式手順に沿って、別途VLEK用cert_chainをKDSから取得し`openssl verify`でチェーンを検証する
- インスタンスのAMD世代(Milan/Genoa等)によってKDSのURLパスが変わる点に注意

## 2. Kata Containersの導入

```bash
# containerdを導入
sudo dnf install -y containerd
sudo systemctl enable --now containerd

# Kata Containers静的tarball(SNP対応版を含む)を取得・展開
sudo dnf install -y zstd
curl -fsSL -o kata-static.tar.zst \
  https://github.com/kata-containers/kata-containers/releases/download/3.31.0/kata-static-3.31.0-amd64.tar.zst
sudo tar --zstd -xvf kata-static.tar.zst -C /
# → /opt/kata 以下に展開される(configuration-qemu-snp.toml 等を含む)
```

## 3. containerdにKata runtimeを登録

```bash
# デフォルト設定を生成
containerd config default | sudo tee /etc/containerd/config.toml

# kata-qemu-snp ランタイムクラスを追記
# ※ Kataは全クラス共通で同じ shim (containerd-shim-kata-v2) を使い、
#    ConfigPath で qemu / qemu-snp / clh などを切り替える
sudo tee -a /etc/containerd/config.toml > /dev/null << 'EOF'

      [plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.kata-qemu-snp]
        runtime_type = "io.containerd.kata.v2"
        privileged_without_host_devices = true
        pod_annotations = ["io.katacontainers.*"]
        [plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.kata-qemu-snp.options]
          ConfigPath = "/opt/kata/share/defaults/kata-containers/configuration-qemu-snp.toml"
EOF

# containerdがshimバイナリ(/opt/kata/bin)を見つけられるようPATHを通す
sudo mkdir -p /etc/systemd/system/containerd.service.d
sudo tee /etc/systemd/system/containerd.service.d/path.conf > /dev/null << 'EOF'
[Service]
Environment="PATH=/opt/kata/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin"
EOF

sudo systemctl daemon-reload
sudo systemctl restart containerd
```

**ポイント**: containerdのバージョンによってCRIプラグインの設定パスが異なる(新: `plugins.'io.containerd.cri.v1.runtime'`、旧: `plugins."io.containerd.grpc.v1.cri"`)。`containerd config default`の出力で確認すること。

## 4. テスト起動

```bash
sudo ctr image pull docker.io/library/busybox:latest

sudo KATA_CONF_FILE=/opt/kata/share/defaults/kata-containers/configuration-qemu-snp.toml \
  ctr run --runtime io.containerd.kata.v2 -t docker.io/library/busybox:latest kata-test sh
```

## 既知の課題(調査中)

エラー: `failed to add any hypervisor device to devices cgroup`

- QEMUハイパーバイザーが使う仮想化デバイス(`/dev/kvm`等)がcgroupに追加できていない
- このインスタンス自体がVM(SEV-SNPゲスト)であるため、ネストされたKVMが有効になっているか確認が必要
- 次の確認コマンド:
  ```bash
  ls -la /dev/kvm /dev/vhost-vsock /dev/sev /dev/sev-guest
  lsmod | grep kvm
  cat /sys/module/kvm_amd/parameters/nested
  ```

## 5. QEMU TCGモード(KVM不要)で動かしてみる

ネストされたKVMが無効で`/dev/kvm`が使えない場合の回避策として、QEMUのソフトウェアエミュレーション(TCG)で動かせるか試した記録。kata-containersのソース(v3.31系, `src/runtime`)を読みながら、実機(AL2023, AWS EC2)で1つずつ仮説を検証した。

### わかったこと(実機検証済み)

1. **cgroupデバイスチェックの壁**: `pkg/resourcecontrol/cgroups.go` の `sandboxDevices()` が、サンドボックス起動前に `/dev/kvm` か `/dev/mshv` の**実在**を無条件に要求する。これはアクセラレータの選択(KVM/TCG)とは無関係なチェック。`/dev/kvm`が無いと `failed to add any hypervisor device to devices cgroup` で即死する。
   - 回避策: ダミーのキャラクタデバイスノードを作成して存在チェックだけ通す(QEMU自体はTCGなら実際にopenしようとしない)。
     ```bash
     sudo mknod /dev/kvm c 10 232
     sudo chmod 666 /dev/kvm
     ```
   - 実機で確認: このダミーノード作成後、cgroupエラーは解消した。

2. **`machine_accelerators`の追記では効かない(仮説が外れた)**: `virtcontainers/qemu_amd64.go` で amd64 の `-machine` オプションに `accel=kvm` が**ハードコード**されている。`virtcontainers/qemu.go` の `getQemuMachine()` は config の `machine_accelerators` をこの既定値に**追記**するだけ(置き換えではない)。
   - 当初「`accel=kvm,accel=tcg` のように追記すれば後勝ちでtcgが有効になるはず」と想定したが、**実機ではKVMが優先され**、`Could not access KVM kernel module: No such device` で失敗した。QEMUのmachineプロパティ解析は、重複キーに対して後勝ちにならない(先勝ち、または2回目の指定が単に無視される)ことが実証された。
   - 対応: configでの追記に頼らず、QEMUバイナリをラッパースクリプトに置き換えて、実行直前にコマンドライン中の `accel=kvm` を強制的に `accel=tcg` へ文字列置換する方式に変更。
     ```bash
     sudo mv /opt/kata/bin/qemu-system-x86_64 /opt/kata/bin/qemu-system-x86_64.real
     sudo tee /opt/kata/bin/qemu-system-x86_64 > /dev/null << 'EOF'
     #!/usr/bin/env bash
     args=()
     for arg in "$@"; do
       arg="${arg//accel=kvm/accel=tcg}"
       args+=("$arg")
     done
     exec /opt/kata/bin/qemu-system-x86_64.real "${args[@]}"
     EOF
     sudo chmod +x /opt/kata/bin/qemu-system-x86_64
     ```
   - これにより `accel=tcg` が正しくQEMUに渡ることは確認できた。

3. **Kata同梱の静的QEMUにTCGが入っていない**: 上記ラッパー経由でも `qemu-system-x86_64.real: invalid accelerator tcg` で失敗。
   ```bash
   /opt/kata/bin/qemu-system-x86_64.real -accel help
   # Accelerators supported in QEMU binary:
   # mshv
   # kvm
   ```
   kata-staticのtarballはKVM(/Hyper-V)専用構成でビルドされており、**TCGは最初からビルドに含まれていない**。configやラッパーでどう頑張ってもこのバイナリではTCGは使えない。

4. **AL2023の標準リポジトリにも完全版QEMUが無い**: `dnf search qemu` では `qemu-img` しか提供されておらず、`qemu-system-x86_64`相当のフルパッケージが存在しない。EPELもAL2023では公式サポート外で使えない。
   - 残る手段は**ソースからTCG有効でビルドする**こと(`setup-kata-tcg.sh` 参照)。

5. **`configuration-qemu-snp.toml` はそもそも対象外**: `confidential_guest = true` でSEV-SNP専用の起動パスに入るため、TCGでは動かない想定。TCGを試すなら**SNP版ではなくプレーンな`configuration-qemu.toml`**を使うこと。

6. **ディスク不足でビルドが失敗**: AL2023インスタンスのルート(`/`)が10GBしかなく、QEMUのビルド(ninja linkの中間オブジェクト)で`No space left on device`。別途20GBの`/data`ボリュームに切り出してビルドして解決(`/data`は別ユーザ所有だったので`chown`が必要だった)。
   ```bash
   git clone --branch v9.2.0 --depth 1 https://github.com/qemu/qemu.git /data/qemu-build
   cd /data/qemu-build
   ./configure --target-list=x86_64-softmmu --enable-kvm --enable-tcg
   make -j$(nproc)
   ```
   ビルド成功。`build/qemu-system-x86_64 -accel help` で `tcg` と `kvm` の両方が出力されることを確認。

7. **`-cpu host` もハードコードされている(2つ目の固定値)**: `accel=tcg`まで通っても `qemu-system-x86_64: CPU model 'host' requires KVM or HVF` で失敗。`virtcontainers/qemu_arch_base.go:206` の `defaultCPUModel = "host"` がハードコードされており(SNP検出時のみ`EPYC-v4`に切り替わる特殊分岐があるだけ)、configからは変更不可。
   - 対応: ラッパースクリプトに`-cpu`オプションの**直後の引数だけ**を狙った置換ロジックを追加(`accel=kvm`の単純な文字列置換と同様の手法だが、`-cpu`の値はピンポイントで書き換える必要がある)。
     ```bash
     prev=""
     for arg in "$@"; do
       orig="$arg"
       arg="${arg//accel=kvm/accel=tcg}"
       if [ "$prev" = "-cpu" ]; then
         arg="${arg/#host/qemu64}"  # 後に max に変更(下記参照)
       fi
       args+=("$arg")
       prev="$orig"
     done
     ```

8. **VM起動に成功、しかし`-cpu qemu64`ではゲスト内でSegfault**: 上記対応で**ようやくKataのVMがTCGで起動し、busyboxのシェル(`/ #`)が返ってくることを確認**。Kata→containerd→QEMU(TCG)の起動パスが通ることはここで実証できた。しかし`ls`を実行すると`Segmentation fault`。`qemu64`という古い汎用CPUモデルが、ゲストカーネル/busyboxバイナリが期待する命令セット拡張(SSE系など)を一部欠いている可能性を考え、`-cpu max`(TCGが対応する範囲で最大限の機能を有効化)に変更して再検証中。
   - `-cpu max`に変えても同じ`ls`での`Segmentation fault`が再現し、**未解決**。次に疑うべきは: ゲストカーネル自体がTCG実行時の特定命令(vDSO経由のrdtsc/clock_gettime等)で誤動作している、もしくはkata-static付属のゲストイメージ(initrd/kernel)がそもそも`host`以外のCPUモデルでの動作を想定していない可能性。`enable_debug = true`でゲストのシリアルコンソール出力(カーネルログ)を見る、または`strace`相当の情報が取れないか確認する必要がある。

### 現在の対応状況

ビルドしたTCG対応QEMU(`/data/qemu-build/build/qemu-system-x86_64`)とラッパースクリプトにより、**Kata Containers + QEMU TCGの起動パスは通ることを実証済み**。当初の目的(KVM無しでKata+QEMUの配線を確認する)はここまでで概ね達成。一方、ゲスト内で`ls`が`Segmentation fault`する問題は未解決で、CPUモデル(`qemu64`→`max`)を変えても再現する。原因調査は次回以降に持ち越し。手順全体は [setup-kata-tcg.sh](setup-kata-tcg.sh) にまとめてあるが、`-cpu`書き換え先は現時点でスクリプトの既定値(`qemu64`)のままなので、`max`で試す場合はラッパー内の置換先を手動で変更すること。

**注意**:
- TCGはソフトウェアエミュレーションのため起動が大幅に遅い。ゲストカーネルのブートでcontainerd/kataのタイムアウトに当たる可能性があるので、`create_container_timeout`等を緩める必要があるかもしれない。
- TCGモードではSEV-SNPのメモリ暗号化(CPU内のSMEエンジン)・attestation(PSPファームウェアによるVCEK/VLEK署名)は検証できない。これらはハードウェア機能そのものでソフトウェアエミュレーションでは再現不可能。TCGで確認できるのは「Kata→containerd→QEMU起動パスの配線が正しいか」のみで、SNP保護機能の検証にはならない。
- 自前ビルドQEMUはkata-static版と細部の挙動(BIOS/ファームウェア組み込み、vhost-user対応など)が異なる可能性があり、別のエラーが出ることもある。
- 本質的な原因(ネストKVMが無効)を解消できるなら、AWS側でネストされた仮想化が有効なインスタンス構成を使う方が筋が良い。TCGはデバッグ用の代替手段と位置づける。
- `/opt/kata/bin/qemu-system-x86_64` のラッパー化は、SNP版含むすべてのKata構成に影響する。実験後は必ず元に戻すこと(`setup-kata-tcg.sh`の`restore`参照)。
