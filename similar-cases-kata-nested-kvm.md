同じ問題に取り組んだ事例は複数あります
1. ネストKVM自体の有効化を試みた事例
How-to: Use KVM nested virtualization to explore Kata Containers — Oracle Linux 7.5上のKVMサーバーで、ベアメタルを使わずにKataを検証したいというまさに同じモチベーション。kvm-intel nested=1をmodprobeで有効化し、ゲストVMに<cpu mode='host-passthrough'>を設定することでネストKVMを通した、という記事。今回の環境(AWS)とはクラウド事業者が違いますが、「ネストKVMが無効でKataが動かない」という壁とその回避策は完全に同型です。

clearlinux/cloud-native-setup Issue #89 — Kataのデプロイスクリプトに「ネスト仮想化が有効か」を事前チェックする機能を追加すべき、という提案。理由は「クラウドベンダーによってはネストVTを提供しないことを選び、kvm-intelモジュールから該当コードを削除している」ため。これは今回遭遇した/dev/kvmが存在しない状況の根本原因そのものです。

2. Kata開発チーム自身がこの問題に直面していた
kata-containers/runtime Issue #820 — Kata開発者のbergwolf氏が2018年に報告。CI環境でkata-checkがネスト仮想化チェックに失敗(open /sys/module/kvm_intel/parameters/nested: no such file or directory)していたため、「一部のクラウドベンダーがkvm-intelモジュールからネストVT機能のコード自体を削除しているケースがある」と指摘し、このチェック自体を不要として削除すべきと提案しています。つまりKataの公式CIパイプライン自体が、クラウド環境でのネストKVM非対応問題に悩まされていた、という記録です。
3. SEV-SNP + Kataのネスト構成(AKS Confidential Containers)は別解だった
検索の過程で、Azure AKSのConfidential Containersが「SEV-SNPで保護されたPod単位のVM」を提供していることが分かりましたが、これはネストSNPではありません。仕組みを見ると、Microsoft HypervisorというL0ハイパーバイザー(実ホスト、PSPを直接所有)が、Pod一つにつき1つのSNP保護VMを**直接(フラットに)**作成しています。つまり「L1ゲストの中でさらにKata+QEMUがL2 SNPゲストを作る」という今回試みた構成ではなく、「PSPを持つ本物のホストがKataのVM作成ロジックを直接叩く」という構成です。これは前回話した「PSP/RMPはL0だけが持つ」という制約と整合的で、Azureはネストを回避することでSNPを実現している、という実例になります。

まとめ
事例	環境	結果
jromers (Oracle Linux on-prem KVM)	自前KVMホスト	ネストKVM有効化で解決
clearlinux Issue #89	各種クラウド	「クラウドによってはネストVT自体が提供されない」と問題提起
kata-containers Issue #820	Kata公式CI	クラウドの制約によりチェック自体を削除する方向で対応
Azure AKS Confidential Containers	Azure(本番)	ネストを回避し、L0が直接SNP VMを作る構成で解決
今回の検証(AWS EC2、ネストKVM無効、TCGで配線確認)は、これら過去の事例と同じ壁(クラウドプロバイダのネストVT非対応)にぶつかり、Azureが採用したような「ネストを回避する」アプローチが実質的な唯一の本番解決策である、という結論で一致しています。

Sources:

How-to: Use KVM nested virtualization to explore Kata Containers
Suggestion: Kata deployment scripts should check that nested virtualization is enabled · Issue #89 · clearlinux/cloud-native-setup
Do not require nested vt · Issue #820 · kata-containers/runtime
Aligning with Kata Confidential Containers to achieve zero trust operator deployments with AKS