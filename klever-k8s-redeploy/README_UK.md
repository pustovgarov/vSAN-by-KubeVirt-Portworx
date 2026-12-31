# Klever Kubernetes Lab — повторне розгортання на трьох чистих VMware VM

**Пакет скриптів: v1.7 (2026-12-30).**

Набір скриптів підготовлений на основі `docs/runbook/Klever_Kubernetes_KubeVirt_Portworx_Headlamp_Runbook_UK.docx` та підтверджених результатів лабораторії.

## 1. Що входить

Комплект містить базові скрипти розгортання платформи та окремий поетапний мережевий сценарій Multus + Kube-OVN з OVS/Geneve і приватною VM-мережею.

- `01-k8s-01-control-plane.sh` — підготовка Control Plane, `kubeadm init`, Calico, Portworx (автоматичне виявлення дисків), KubeVirt, CDI, Headlamp.
- `02-k8s-02-worker.sh` — підготовка другого вузла, read-only інвентаризація дисків, `kubeadm join`.
- `03-k8s-03-worker.sh` — підготовка третього вузла, read-only інвентаризація дисків, `kubeadm join`.
- `04-kube-ovn-networking.sh` — сьомий етап основної послідовності: Multus, Kube-OVN, OVS/Geneve та приватна VM-мережа.
- `lib/klever-common.sh` — спільні перевірки й однакова підготовка ОС на всіх трьох вузлах.
- `templates/portworx-spec-central-template.yaml` — підготовлений StorageCluster YAML на основі конфігурації Portworx Central; використовується як шаблон, а не застосовується напряму.
- `templates/portworx-operator-26.5.1.yaml` — Operator manifest для Portworx Central bundle.
- `templates/kube-ovn-values.yaml` — зафіксовані overrides для Kube-OVN Chart v2 `v1.16.15` у режимі secondary CNI.
- `templates/vm-net-01.yaml` — VPC, приватна Subnet і NAD першої VM-мережі `10.20.10.0/24`.
- `templates/vm-net-test-pods.yaml` — необов’язкові тимчасові Pods для міжвузлового smoke test; видаляються окремою командою.
- `docs/images/headlamp-vm-net-01.png` — знімок Headlamp, у якому NAD `vm-net-01` доступний у формі створення VM.
- `lib/scan_portworx_node.py` — автоматично і read-only сканує NVMe на кожному вузлі через тимчасовий scanner Pod.
- `templates/portworx-disk-scan-pod.yaml` — Pod-шаблон для тимчасового сканування host block devices з read-only mounts.
- `lib/generate_portworx_spec.py` — генерує node-specific StorageCluster із Central template та результатів live discovery.

Це не один безконтрольний bootstrap. Команди запускаються поетапно, з перевірками між етапами.

## 2. Зафіксована архітектура

| Вузол | Hostname | Management | Kubernetes cluster | Storage |
|---|---|---:|---:|---:|
| Control Plane | `k8s-01` | `10.0.0.11/24` | `10.1.0.11/24` | `10.2.0.11/24` |
| Worker 1 | `k8s-02` | `10.0.0.12/24` | `10.1.0.12/24` | `10.2.0.12/24` |
| Worker 2 | `k8s-03` | `10.0.0.13/24` | `10.1.0.13/24` | `10.2.0.13/24` |

- OS: Ubuntu Server 24.04.5 LTS (Noble), amd64.
- VMware Workstation: 8 vCPU / 10 GB RAM на VM.
- VMDK: один системний NVMe 128 GB + два додаткові NVMe VMDK по 128 GB на кожну VM.
- VMware NIC: 3 × E1000 на кожній VM, підключені до VMnet1 / VMnet2 / VMnet3.
- Linux логічні інтерфейси: `bond-lan`, `bond-cluster`, `bond-storage`.
- Gateway/DNS: `10.0.0.1`, default route тільки через `bond-lan`.
- Kubernetes DNS domain: `cluster.local`.
- Pod CIDR: `172.20.0.0/16`.
- Service CIDR: `10.96.0.0/12`.

### Важливо про VMware NIC та Netplan

У runbook зафіксовані назви логічних інтерфейсів і IP, але немає повної підтвердженої таблиці фізичних Linux NIC (MAC → VMware Network Adapter/VMnet) для нових VM. Тому скрипти **не генерують і не застосовують Netplan автоматично**.

Перед `prepare` на кожній VM:

```bash
ip -br link
ip -br addr
ip route
```

Зіставте MAC-адреси та фізичні адаптери з VMware Settings → Network Adapter 1/2/3 → VMnet1/2/3. Налаштуйте Netplan так, щоб після перезавантаження були саме `bond-lan`, `bond-cluster`, `bond-storage` з IP з таблиці вище. Скрипт перевіряє наявність цих логічних інтерфейсів, адрес і default route; якщо чогось бракує — зупиняється, не змінюючи Netplan.

## 3. Особливе правило дисків — VMware може змінити порядок NVMe

**Не використовуйте `/dev/nvme0nX` як постійні ідентифікатори дисків.** Нумерація NVMe може відрізнятися між вузлами та після перезавантаження; для StorageCluster застосовуються стабільні EUI-шляхи `/dev/disk/by-id/`.

Порядок безпечного підключення дисків:

1. Під час інсталяції Ubuntu залиште підключеним лише системний VMDK.
2. Встановіть Ubuntu на системний диск і перевірте завантаження.
3. Вимкніть VM.
4. Підключіть два додаткові NVMe VMDK 128 GB.
5. Увімкніть VM і виконайте відповідний скрипт `inventory`.
6. Переконайтеся, що на кожній VM видно три NVMe-диски по 128 GiB і що системний диск з `/` можна однозначно визначити.

Команда `inventory` виконує лише читання: `nvme list`, `lsblk`, listing by-id/by-path та `wipefs -n`. Вона **не виконує** `wipefs -a`, `mkfs`, `pvcreate`, partitioning чи інше очищення.

Для Portworx ручне заповнення CSV не потрібне. На етапі E скрипт автоматично сканує всі три вузли, знаходить системний диск, виявляє два додаткові raw NVMe та формує per-node mapping Data/Metadata за підтвердженою VMware NVMe namespace convention. У StorageCluster записуються стабільні EUI `/dev/disk/by-id` шляхи, а не тимчасові `/dev/nvme0nX`.

## 4. Підготовка нових Ubuntu VM

На кожній VM:

1. Встановіть Ubuntu Server 24.04.5 LTS.
2. Створіть однаковий адміністративний користувач `tron` (на `k8s-01` він використовується для kubeconfig).
3. Налаштуйте мережу та перевірте три `bond-*` інтерфейси.
4. Переконайтеся, що VMware nested virtualization увімкнено для VM (Intel VT-x/EPT або AMD-V/RVI — залежно від CPU хоста).
5. Після встановлення Ubuntu оновіть ОС і перезавантажте VM:

```bash
sudo apt update
sudo apt full-upgrade -y
sudo reboot
```

Після reboot скопіюйте весь розпакований каталог `klever-k8s-redeploy` на кожну VM. Наприклад, у `/home/tron/klever-k8s-redeploy/`.

## 5. Послідовність виконання

### Етап A — підготовити всі три вузли

На `k8s-01`:

```bash
cd ~/klever-k8s-redeploy
sudo ./01-k8s-01-control-plane.sh prepare
sudo ./01-k8s-01-control-plane.sh inventory
```

На `k8s-02`:

```bash
cd ~/klever-k8s-redeploy
sudo ./02-k8s-02-worker.sh prepare
sudo ./02-k8s-02-worker.sh inventory
```

На `k8s-03`:

```bash
cd ~/klever-k8s-redeploy
sudo ./03-k8s-03-worker.sh prepare
sudo ./03-k8s-03-worker.sh inventory
```

Після `prepare` на всіх трьох вузлах перевірте міжвузлову доступність усіх трьох мереж. Приклад з `k8s-01`:

```bash
ping -c 3 10.0.0.12
ping -c 3 10.0.0.13
ping -c 3 10.1.0.12
ping -c 3 10.1.0.13
ping -c 3 10.2.0.12
ping -c 3 10.2.0.13
```

За потреби повторіть у протилежному напрямку з worker-вузлів. Не переходьте до `kubeadm init`, якщо management/cluster/storage connectivity не відповідає очікуванням.

Що робить `prepare`:

- встановлює hostname;
- оновлює керований блок `/etc/hosts` з усіма трьома адресами кожного вузла;
- перевіряє bond/IP/default route/DNS;
- вимикає swap і коментує swap-записи у `/etc/fstab` (попередньо створює backup);
- вмикає `overlay` і `br_netfilter`, задає Kubernetes sysctl;
- встановлює containerd `2.3.6`, crictl `1.37.0`, kubelet/kubeadm/kubectl `1.37.4`;
- встановлює Portworx prerequisite packages;
- налаштовує `SystemdCgroup = true` та `device_ownership_from_security_context = true` у containerd;
- фіксує пакетні версії через `apt-mark hold`.

Скрипт не робить `apt full-upgrade` і не перезавантажує VM автоматично. Якщо під час оновлення Ubuntu було змінено ядро — виконайте reboot вручну перед `prepare`.

### Етап B — створити Kubernetes Control Plane

Тільки на `k8s-01`:

```bash
sudo ./01-k8s-01-control-plane.sh init
```

Скрипт створює `/root/kubeadm-config.yaml` з такими значеннями:

- Kubernetes `v1.37.4`;
- Control Plane endpoint `10.0.0.11:6443`;
- Pod CIDR `172.20.0.0/16`;
- Service CIDR `10.96.0.0/12`;
- CRI socket `unix:///run/containerd/containerd.sock`;
- kubelet node IP `10.0.0.11`.

Після `kubeadm init` копіює `/etc/kubernetes/admin.conf` у `/home/tron/.kube/config`, а також друкує тимчасовий kubeadm token і CA hash для worker join. Token має TTL 24 години.

### Етап C — приєднати workers

На `k8s-02`:

```bash
sudo ./02-k8s-02-worker.sh join
```

На `k8s-03`:

```bash
sudo ./03-k8s-03-worker.sh join
```

Кожен скрипт окремо попросить kubeadm token та CA hash, надруковані `k8s-01` після `init`. Worker join використовує management endpoint `10.0.0.11:6443` та CRI socket containerd.

Після обох join на `k8s-01`:

```bash
kubectl get nodes -o wide
```

Перед Calico очікується, що всі три Node objects зареєстровані. Статус Ready може бути `NotReady` до встановлення CNI — це проміжний стан.

### Етап D — встановити Calico 3.33.1

На `k8s-01`, після реєстрації трьох Node objects:

```bash
sudo ./01-k8s-01-control-plane.sh calico
```

Параметри з runbook:

- BGP Disabled;
- node autodetection через `bond-cluster`;
- VXLAN;
- Pod CIDR `172.20.0.0/16`;
- NAT outgoing enabled.

Перевірте:

```bash
kubectl get nodes -o wide
kubectl get pods -A -o wide
kubectl get tigerastatus
```

Усі три вузли мають перейти в Ready; Calico status має бути Available, not Degraded.

Calico manifests (`v3_projectcalico_org.yaml` і `tigera-operator.yaml`) застосовуються через Server-Side Apply. Після створення `Installation/default` скрипт очікує умову `Ready`, а потім перевіряє Calico DaemonSet, controller, Typha, CoreDNS і готовність усіх вузлів.

### Етап E — Portworx Enterprise 3.7.2 (автоматичне виявлення дисків)

Крок E не вимагає CSV, ручного введення EUI або ручного редагування StorageCluster YAML. Використовуються Portworx Central 3.7.2 template та Operator manifest 26.5.1. Під час `portworx-plan` скрипт створює тимчасовий namespace і по одному scanner Pod на кожному вузлі; Pod-и запускають read-only перевірки host NVMe через змонтовані read-only `/`, `/dev`, `/proc` та `/sys`. Scanner контейнер має `privileged: true`, оскільки runtime default security profile блокує частину read-only ioctl під час `wipefs --no-act` на host block devices. Privileged доступ обмежений короткоживучим Pod без hostPID, hostNetwork і ServiceAccount token; усі host mounts залишаються read-only, а scanner виконує лише команди читання. Після завершення всі тимчасові Kubernetes-об'єкти видаляються.

**Правило автоматичного вибору для цього VMware стенду:**

- Скрипт читає mountinfo хостового PID 1 (а не mount namespace scanner-контейнера), визначає root filesystem source та фізичний диск через ланцюжок `lsblk`; root disk ніколи не передається Portworx.
- Перевіряє, що на кожному вузлі рівно три NVMe-диски, а root disk має NVMe namespace ID `0x1`.
- NVMe namespace ID `0x2` автоматично призначається Data.
- NVMe namespace ID `0x3` автоматично призначається окремим Metadata device для PX-StoreV2.
- Для кожного диска скрипт знаходить EUI та перевіряє відповідний `/dev/disk/by-id/nvme-eui.*` symlink. `/dev/nvme0nX` використовується лише для діагностики, не в StorageCluster.
- Якщо на кандидатові є partition, filesystem, mountpoint, `wipefs` signature або device-mapper/RAID holder, скрипт зупиняється і нічого не provisioning-ить. Він не намагається автоматично очищати диск.
- Для Metadata перевіряється мінімум 64 GB; наші VMDK по 128 GiB задовольняють цю мінімальну вимогу.

Розподіл NSID `1/2/3` — це зафіксована конвенція саме нашої поточної VMware-конфігурації, підтверджена інвентаризаціями всіх трьох вузлів. Якщо змінити порядок NVMe-пристроїв у VMware, scanner відмовиться продовжувати, коли root/NSID layout перестане відповідати цій конвенції. Ніяких ручних CSV правити не потрібно.

**Уточнення за документацією Portworx:** `spec.storage.useAll: true` за замовчуванням означає використання доступних, неформатованих і нерозмічених пристроїв. `spec.storage.forceUseDisks: true` дозволяє використовувати диск навіть за наявності filesystem і Portworx може очистити його. У Portworx Central також є окрема опція для використання unmounted drives навіть із partition/filesystem, але mounted devices залишаються виключеними. У нашому generated spec явно задано `useAll: false` та `forceUseDisks: false`, а Data/Metadata пристрої перераховуються явно після live-перевірки. Для PX-StoreV2 окремий `systemMetadataDevice` обов'язковий; мінімум — 64 GB, а для великих або high-ingress кластерів документація рекомендує 256 GB. 128 GiB у нашому лабораторному стенді перевищує мінімум, але не дорівнює production-рекомендації 256 GB.

**Крок E1 — автоматичний план без запису на block devices:**

На `k8s-01` із каталогу скриптів:

```bash
sudo ./01-k8s-01-control-plane.sh portworx-plan
```

Скрипт:

1. Перевіряє, що всі три Node `Ready`, а Calico `Installation/default` має `Ready=True`, `Degraded=False`.
2. Створює короткоживучі read-only scanner Pod-и, закріплені за `k8s-01`, `k8s-02`, `k8s-03`; не використовує SSH, CSV або введення шляхів дисків.
3. На кожному вузлі визначає root disk, два додаткові raw NVMe, NSID, EUI, розмір та `/dev/disk/by-id` шлях. Відхиляє неоднозначну або неочікувану конфігурацію.
4. Формує audit JSON `/opt/klever-lab/portworx/portworx-disks.auto-discovered.json` та StorageCluster YAML `/opt/klever-lab/portworx/portworx-spec.generated.yaml`. Під час `portworx` після запуску Operator повторює сканування та вимагає, щоб усі EUI/ролі залишилися незмінними.
5. Зберігає Central-параметри: Portworx 3.7.2, built-in etcd, TLS KVDB, Cert-Manager, bond-storage/bond-lan, Stork, CSI, Monitoring/Prometheus, Autopilot та Telemetry; додає лабораторні PVC-controller ports і дозвіл запуску на control-plane.
6. Вказує окремий Data EUI path і `systemMetadataDevice` для кожного вузла, глобальні `devices: []`, `useAll: false` та `forceUseDisks: false`.
7. Видаляє тимчасовий namespace разом зі scanner Pod-ами та ConfigMap. Не виконує `kubectl apply` StorageCluster, `wipefs -a`, `mkfs`, `pvcreate` або будь-якого запису на block devices.

Переглянь результат:

```bash
sudo less /opt/klever-lab/portworx/portworx-spec.generated.yaml
sudo less /opt/klever-lab/portworx/portworx-disks.auto-discovered.json
```

**Крок E2 — встановлення:**

Після успішного плану виконай:

```bash
sudo ./01-k8s-01-control-plane.sh portworx
```

Скрипт виконує live discovery без ручного вводу дисків, друкує автоматично вибрані EUI та просить підтвердження `CONFIRM_AUTO_DISCOVERED_DISKS`. Далі встановлює bundled Operator 26.5.1, чекає CRD і повторює read-only NVMe discovery безпосередньо перед provisioning. Якщо mapping змінився, скрипт зупиняється та показує diff. Якщо mapping ідентичний, виконує `kubectl apply --dry-run=server` і просить друге підтвердження `APPLY_PORTWORX_STORAGECLUSTER`. Лише після цього створює StorageCluster і передає Portworx доступ до шести вибраних NVMe VMDK.

Після застосування скрипт чекає на `StorageCluster phase=Running` до 30 хвилин і показує StorageCluster та pod-и namespace `portworx`.

**Зверни увагу:** `portworx-plan` створює тимчасові Kubernetes scanner-об'єкти для читання стану block devices. Вони мають read-only mounts і автоматично видаляються після сканування. Для підтвердження правильності скрипта не потрібно вводити диск вручну.

### Етап F — KubeVirt 1.10.0

На `k8s-01`, після того як Portworx створив `px-rwx-block-kubevirt`:

```bash
sudo ./01-k8s-01-control-plane.sh kubevirt
```

Скрипт використовує server-side apply для KubeVirt Operator (CRD завеликий для звичайного client-side apply), застосовує CR, чекає `Phase=Deployed`, додає control-plane toleration для `node-role.kubernetes.io/control-plane:NoSchedule`, перевіряє `virt-handler` 3/3 і встановлює `virtctl` 1.10.0.

### Етап G — CDI 1.67.0

```bash
sudo ./01-k8s-01-control-plane.sh cdi
```

Скрипт завантажує офіційні release manifests CDI `v1.67.0`, перевіряє наявність `HonorWaitForFirstConsumer`, встановлює Operator і CDI CR, після готовності налаштовує `scratchSpaceStorageClass: px-cdi-scratch`.

### Етап H — Headlamp 0.46.0, KubeVirt Plugin 0.3.1 та Basic Auth

На `k8s-01`:

```bash
sudo ./01-k8s-01-control-plane.sh headlamp
```

Скрипт встановлює Helm `3.22.2` (перевірка SHA-256), Chart/App Headlamp `0.46.0`, Plugin Manager і KubeVirt Plugin `0.3.1`. Сам Headlamp Service має тип `ClusterIP`; прямого NodePort для Headlamp немає.

Під час першого запуску скрипт:

1. Перевіряє наявність `apache2-utils` і за потреби встановлює його.
2. Якщо є створений оператором файл `~/.headlamp-auth/.htpasswd` із bcrypt-записом `vmadmin`, імпортує його без читання чи показу відкритого пароля. Інакше запитує пароль `vmadmin` двічі в інтерактивному терміналі (мінімум 12 символів).
3. Зберігає локальний хеш у `/opt/klever-lab/headlamp-auth/.htpasswd` з правами `0600` у каталозі `0700`; створює/оновлює Kubernetes Secret `headlamp-basic-auth` у namespace `headlamp`.
4. Налаштовує `config.unsafeUseServiceAccountToken: true` для Headlamp. Nginx Basic Auth є зовнішньою точкою автентифікації; запити Headlamp виконуються з правами ServiceAccount самого Headlamp Pod.
5. Розгортає Nginx reverse proxy `headlamp-basic-proxy`. Nginx читає bcrypt-файл із read-only Secret volume, використовує writable `/tmp` для всіх тимчасових файлів і працює без root та без ServiceAccount token.
6. Публікує **лише проксі** через NodePort `30080` та обмежує kube-proxy `nodePortAddresses` підмережею `10.0.0.0/24`.

Єдина адреса входу (management LAN):

```text
http://10.0.0.11:30080
```

У браузері з'явиться Basic Auth prompt: користувач `vmadmin` і пароль, заданий під час встановлення. Інший Node IP теж може приймати той самий NodePort, якщо він доступний у management subnet, але рекомендована адреса для користувачів — `10.0.0.11:30080`.

**Зміна пароля:**

```bash
sudo ./01-k8s-01-control-plane.sh headlamp-password
```

Команда запитує новий пароль двічі, оновлює Secret і перезапускає Nginx proxy. Ім'я користувача залишається `vmadmin`.

**Перевірка:**

```bash
kubectl get deployments,services -n headlamp -o wide
kubectl get secret headlamp-basic-auth -n headlamp
kubectl logs deployment/headlamp-basic-proxy -n headlamp -c nginx --tail=50
```

Очікувано: Headlamp Service `ClusterIP:80`; `headlamp-basic-proxy` — `NodePort:80:30080/TCP`; обидва Deployment Ready `1/1`.

**Модель доступу та безпека:** Nginx перевіряє логін/пароль, а Headlamp використовує ServiceAccount Pod із `cluster-admin`. Тому кожен, хто має Basic Auth credentials, фактично отримує адміністративні права в усьому кластері. Це спрощена модель для довіреної лабораторної мережі, не персональна автентифікація Kubernetes і не production-рішення. NodePort обмежений management subnet, але HTTP Basic Auth не шифрує credentials під час передавання; не маршрутизуйте цей endpoint через недовірені мережі й не публікуйте його в Інтернет. Для доступу поза ізольованою LAN спочатку додайте HTTPS.

### Етап 7 — Multus, Kube-OVN та OVS

Виконуйте лише після того, як Kubernetes, Calico та три вузли `Ready`. Усі команди нижче виконуються на `k8s-01` від звичайного користувача `tron` (не через `sudo`):

```bash
cd ~/klever-k8s-redeploy
./04-kube-ovn-networking.sh preflight
```

Перед `multus` створіть локальну резервну копію `/etc/cni/net.d/` на кожному вузлі:

```bash
sudo mkdir -p /var/backups/cni-before-multus-YYYYMMDD
sudo cp -a /etc/cni/net.d/. /var/backups/cni-before-multus-YYYYMMDD/
```

Після підтвердження, що `10-calico.conflist` збережений на кожному вузлі, виконайте етапи окремо:

```bash
./04-kube-ovn-networking.sh multus
./04-kube-ovn-networking.sh kube-ovn
./04-kube-ovn-networking.sh vm-net-01
./04-kube-ovn-networking.sh verify
```

`multus` завантажує thick DaemonSet із Git tag `v4.3.1`, фіксує image `v4.3.1-thick`, робить server-side dry-run і чекає DaemonSet та NAD CRD. `kube-ovn` завантажує Chart v2 `v1.16.15`, встановлює node labels/annotations для трьох OVN-вузлів і перевіряє server-side rendering (`ovn-central` 3 replicas) перед реальним `helm install`. Якщо release уже існує, скрипт зупиняється замість автоматичного upgrade. `vm-net-01` створює VPC, Subnet і NAD; `Subnet` є приватною та без NAT.

Необов’язковий smoke test двох Pods на `k8s-01` і `k8s-03` можна створити окремою командою (вона додає toleration для control-plane taint на першому Pod):

```bash
./04-kube-ovn-networking.sh test-pods
```

Після створення перевірте адреси `net1` через `network-status` і виконайте ping в обох напрямках. Після перевірки зв’язку видаліть тестові Pods командою `cleanup-test-pods`; VPC, Subnet і NAD залишаються.

Після перевірки зв’язку видаліть лише тестові Pods (VPC, Subnet і NAD залишаються):

```bash
./04-kube-ovn-networking.sh cleanup-test-pods
```



У Headlamp KubeVirt Plugin мережа `vm-net-01` доступна у формі створення VM як `Network Attachment` із binding `Bridge`.

## 6. Межі автоматизації

- Netplan налаштовується вручну: скрипти перевіряють наявність очікуваних bond-інтерфейсів, адрес і маршруту.
- Portworx виконує live read-only scan дисків на всіх трьох вузлах; застосування StorageCluster потребує двох явних підтверджень.
- Headlamp є основним GUI. KubeVirt Manager — необов’язковий додатковий інтерфейс і не встановлюється базовими скриптами.
- Етап 7 розгортає Multus, Kube-OVN та керований ним OVS, створює `vm-net-01` і не змінює Netplan або наявні bond-інтерфейси.

## 7. Перевірки після розгортання

```bash
kubectl get nodes -o wide
kubectl get pods -A -o wide
kubectl get tigerastatus
kubectl get storagecluster -n portworx
kubectl get storageclass
kubectl get kubevirt kubevirt -n kubevirt
kubectl get cdi cdi -n cdi
kubectl get pods -n headlamp -o wide
kubectl get deployments,services -n headlamp -o wide
kubectl get secret headlamp-basic-auth -n headlamp
kubectl get daemonsets,deployments -n kube-system | grep -E 'kube-multus|kube-ovn|ovn-central|ovs-ovn'
kubectl get vpcs
kubectl get subnets
kubectl get network-attachment-definitions -n default
```

## 8. Безпека та повторний запуск

- `prepare` можна повторити, але перед цим перегляньте backup config, якщо редагували containerd вручну.
- `init` призначений для чистого `k8s-01` і відмовиться працювати, якщо знайде попередній `/etc/kubernetes/admin.conf` або etcd member data.
- `join` відмовиться повторно приєднувати вузол, якщо `/etc/kubernetes/kubelet.conf` вже існує.
- Не запускайте `kubeadm reset` як спосіб виправити помилку без окремого плану.
- Не використовуйте `/dev/nvme0nX` як готову карту дисків; орієнтуйтеся на результати live discovery та EUI-шляхи `/dev/disk/by-id/`.
- Portworx StorageClass з runbook використовували `reclaimPolicy: Delete`; видалення PVC може видалити Portworx volume.
- Зберігайте Portworx Central ZIP оригіналом; редагуйте тільки копію `portworx-spec.yaml`.
- Не видаляйте `/opt/klever-lab/headlamp-auth/.htpasswd` і Secret `headlamp-basic-auth`, якщо хочете зберегти поточний логін/пароль. Для штатної ротації використовуйте `headlamp-password`, а не редагуйте Secret вручну.
- Не створюйте окремий NodePort для Headlamp напряму: зовнішнім сервісом має залишатися тільки `headlamp-basic-proxy` на `30080`.

## 9. Швидкий довідник команд

Команди мережевого етапу 7 виконуються на `k8s-01` від користувача `tron`:

| Команда | Призначення |
|---|---|
| `./04-kube-ovn-networking.sh preflight` | Read-only перевірка вузлів, Calico та bond-cluster |
| `./04-kube-ovn-networking.sh multus` | Multus Thick v4.3.1 |
| `./04-kube-ovn-networking.sh kube-ovn` | Kube-OVN v1.16.15, secondary CNI, OVS/Geneve |
| `./04-kube-ovn-networking.sh vm-net-01` | VPC + private Subnet + NAD |
| `./04-kube-ovn-networking.sh verify` | Перевірка компонентів, br-int і Geneve |
| `./04-kube-ovn-networking.sh test-pods` | Створює два тимчасові smoke-test Pods |
| `./04-kube-ovn-networking.sh cleanup-test-pods` | Видаляє лише два тимчасові smoke-test Pods |



| Вузол | Підготовка | Інвентаризація | Join / Init |
|---|---|---|---|
| k8s-01 | `sudo ./01-k8s-01-control-plane.sh prepare` | `sudo ./01-k8s-01-control-plane.sh inventory` | `sudo ./01-k8s-01-control-plane.sh init` |
| k8s-02 | `sudo ./02-k8s-02-worker.sh prepare` | `sudo ./02-k8s-02-worker.sh inventory` | `sudo ./02-k8s-02-worker.sh join` |
| k8s-03 | `sudo ./03-k8s-03-worker.sh prepare` | `sudo ./03-k8s-03-worker.sh inventory` | `sudo ./03-k8s-03-worker.sh join` |



## Поточна структура пакета

Етап 7 входить до основної послідовності розгортання та завершує налаштування мережевої підсистеми для віртуальних машин.
