# Klever Kubernetes Lab — повторне розгортання на трьох чистих VMware VM

**Пакет скриптів: v1.7 (2026-12-30).**

Набір скриптів підготовлений на основі `Klever_Kubernetes_KubeVirt_Portworx_Headlamp_Runbook_UK_v1.10.docx` та підтверджених результатів лабораторії.

## 1. Що входить

Версія комплекту: **v1.7** (30.12.2026). У v1.7 збережено базові скрипти v1.6 і додано окреме поетапне розгортання Multus + Kube-OVN secondary networking з OVS/Geneve та першу ізольовану VM-мережу.

- `01-k8s-01-control-plane.sh` — підготовка Control Plane, `kubeadm init`, Calico, Portworx (автоматичне виявлення дисків), KubeVirt, CDI, Headlamp.
- `02-k8s-02-worker.sh` — підготовка другого вузла, read-only інвентаризація дисків, `kubeadm join`.
- `03-k8s-03-worker.sh` — підготовка третього вузла, read-only інвентаризація дисків, `kubeadm join`.
- `04-kube-ovn-networking.sh` — окремі команди `preflight`, `multus`, `kube-ovn`, `vm-net-01`, `verify`, `test-pods` та `cleanup-test-pods`; не є частиною початкового bootstrap.
- `lib/klever-common.sh` — спільні перевірки й однакова підготовка ОС на всіх трьох вузлах.
- `templates/portworx-spec-central-template.yaml` — раніше збережений і модифікований StorageCluster YAML із Portworx Central; використовується як шаблон, а не застосовується напряму.
- `templates/portworx-operator-26.5.1.yaml` — Operator manifest із попереднього Central bundle.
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

**Не використовуйте старі `/dev/nvme0n1`, `/dev/nvme0n2`, `/dev/nvme0n3` як постійну відповідність.** У попередньому розгортанні номер системного диска був різним на різних вузлах, а для одного вузла by-path та `lsblk` не збігалися.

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

Скрипт v1.2 застосовує обидва Calico manifests (`v3_projectcalico_org.yaml` і `tigera-operator.yaml`) через Server-Side Apply, оскільки великий CRD `installations.operator.tigera.io` перевищує ліміт розміру анотації client-side apply. Після створення `Installation/default` скрипт чекає на її умову `Ready`, а вже потім перевіряє Calico DaemonSet, controller, Typha, CoreDNS та готовність усіх вузлів. Це усуває передчасну перевірку namespace `calico-system`, який створює Operator асинхронно.

### Етап E — Portworx Enterprise 3.7.2 (автоматичне виявлення дисків у v1.5)

У v1.5 крок E не вимагає CSV, ручного введення EUI або ручного редагування StorageCluster YAML. Пакет містить збережений Portworx Central 3.7.2 template та Operator manifest 26.5.1. Під час `portworx-plan` скрипт створює тимчасовий namespace і по одному scanner Pod на кожному вузлі; Pod-и запускають read-only перевірки host NVMe через змонтовані read-only `/`, `/dev`, `/proc` та `/sys`. Scanner контейнер має `privileged: true`, оскільки runtime default security profile блокує частину read-only ioctl під час `wipefs --no-act` на host block devices. Privileged доступ обмежений короткоживучим Pod без hostPID, hostNetwork і ServiceAccount token; усі host mounts залишаються read-only, а scanner виконує лише команди читання. Після завершення всі тимчасові Kubernetes-об'єкти видаляються.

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

### Етап I — Multus і Kube-OVN secondary networking (v1.7)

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

Після створення перевірте адреси `net1` через `network-status` і виконайте ping в обох напрямках. У контрольній точці 30.12.2026 отримано `10.20.10.13` та `10.20.10.12`; ping пройшов 5/5 без втрат. Видалення цих Pods після тесту в контрольній точці ще не підтверджене. Перед наступним етапом перевірте `kubectl get pods -n default | grep vm-net-test` і, якщо Pods залишилися, виконайте `./04-kube-ovn-networking.sh cleanup-test-pods`.

Після перевірки зв’язку видаліть лише тестові Pods (VPC, Subnet і NAD залишаються):

```bash
./04-kube-ovn-networking.sh cleanup-test-pods
```

У контрольній точці 30.12.2026 два Pods на різних вузлах отримали `net1` адреси `10.20.10.13` та `10.20.10.12`; ping в обох напрямках пройшов 5/5 без втрат. Видалення цих тимчасових Pods після тесту в контрольній точці ще не підтверджене; перевірте їх відсутність перед наступним етапом.

У Headlamp KubeVirt Plugin NAD `vm-net-01` відображається у формі створення VM з типом `Network Attachment` і binding `Bridge`. Це підтверджує видимість NAD у GUI, але не означає, що VM уже створена або запущена. Поточна VM із мережею `vm-net-01` ще не створювалася.

## 6. Що навмисно не автоматизовано

- Netplan: реальні Linux NIC і їх MAC-адреси на нових VM мають бути зіставлені з VMware VMnet вручну; повного map у runbook немає.
- Portworx selection тепер автоматизовано live read-only scan. Скрипт не запускає `wipefs -a`, `mkfs`, `pvcreate`; provisioning можливий тільки після двох явних підтверджень.
- KubeVirt Manager 1.5.4: він був у runbook як додатковий GUI, але основний workflow — Headlamp. У цьому наборі він не встановлюється автоматично.
- Основні скрипти `01`–`03` не встановлюють Multus/Kube-OVN автоматично. За потреби мережеве розширення запускається окремо через `04-kube-ovn-networking.sh`. На дату 30.12.2026 підтверджено одну приватну мережу `vm-net-01`; інші VM-мережі, VLAN trunk, четвертий NIC, OpenWrt routing і Internet NAT ще не реалізовані.
- KubeVirt Metrics endpoint: залишено окремим наступним етапом.
- Windows Server 2025 VM та ISO/PVC: створюються після готовності Portworx, KubeVirt і CDI. Не переносимо старі etcd objects; VM створюється заново через Headlamp.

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
- Не використовуйте старі `/dev/nvme0nX` з попередньої інсталяції як готову карту.
- Portworx StorageClass з runbook використовували `reclaimPolicy: Delete`; видалення PVC може видалити Portworx volume.
- Зберігайте Portworx Central ZIP оригіналом; редагуйте тільки копію `portworx-spec.yaml`.
- Не видаляйте `/opt/klever-lab/headlamp-auth/.htpasswd` і Secret `headlamp-basic-auth`, якщо хочете зберегти поточний логін/пароль. Для штатної ротації використовуйте `headlamp-password`, а не редагуйте Secret вручну.
- Не створюйте окремий NodePort для Headlamp напряму: зовнішнім сервісом має залишатися тільки `headlamp-basic-proxy` на `30080`.

## 9. Команди скриптів — коротко

Мережеве розширення запускається окремо на `k8s-01` від користувача `tron`:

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


## Версія 1.1 — виправлення CRI у containerd

У v1.0 `install_containerd()` зберігав наявний `/etc/containerd/config.toml`, але не перевіряв `disabled_plugins`. На чистому вузлі пакет `containerd.io` може залишити `disabled_plugins = ["cri"]`; у такому разі `crictl` повертає `unknown service runtime.v1.RuntimeService`, і kubeadm не зможе використовувати containerd.

У v1.1 спільна бібліотека видаляє тільки запис `cri` з top-level `disabled_plugins`, зберігаючи інші disabled plugins, та перевіряє `crictl info` до встановлення Kubernetes-пакетів. Якщо CRI gRPC API недоступний, `prepare` зупиняється з діагностикою.

Після застосування v1.1 на вузлі перевірте:

```bash
sudo grep -n '^disabled_plugins' /etc/containerd/config.toml || true
sudo ctr plugins ls | grep -Ei 'cri|TYPE'
sudo crictl info >/dev/null && echo 'CRI OK'
```

Очікується, що `cri` не входить до `disabled_plugins`, а `crictl info` завершується успішно.


## Версія 1.2 — Calico Server-Side Apply та очікування готовності

У v1.2 обидва великі Calico manifests застосовуються командою `kubectl apply --server-side --force-conflicts`, щоб уникнути помилки `metadata.annotations: Too long` під час client-side apply. Після застосування `Installation/default` скрипт чекає на `condition=Ready`, а потім на завершення rollout `calico-node`, `calico-kube-controllers`, `calico-typha`, CoreDNS та переходу всіх трьох Node у `Ready`. Це не дає скрипту передчасно завершитися, коли Tigera Operator ще створює namespace `calico-system` і його компоненти.

У цій версії не змінювалися Kubernetes, containerd, Calico, Portworx, KubeVirt, CDI чи Headlamp версії; оновлено порядок застосування та перевірки етапу Calico.


## Версія 1.3 — автоматизація етапу Portworx

У v1.3 у пакет додано збережені Central manifests: StorageCluster spec template і Operator 26.5.1. Додано поточну per-node disk map з EUI, VMware NVMe slot/namespace ID, by-id/by-path та станом сигнатур. `portworx-plan` автоматично формує та перевіряє StorageCluster YAML з per-node дисками за стабільними EUI by-id шляхами. `portworx` без параметрів встановлює bundled Operator, чекає CRD, виконує server-side dry-run і вимагає два незалежні підтвердження перед застосуванням StorageCluster. Старі volatile `/dev/nvme0nX` шляхи зі збереженого candidate template не використовуються.


## Версія 1.4 — автоматичний live NVMe discovery для Portworx

У v1.4 видалено залежність від `storage-disk-map.current.csv` та ручного заповнення disk map. `portworx-plan` створює тимчасові scanner Pod-и на кожному вузлі з read-only host mounts; scanner визначає root disk із mountinfo хостового PID 1 і mount ancestry, перевіряє два додаткові NVMe як unpartitioned/unmounted/без filesystem та `wipefs` signatures, зіставляє EUI, а Data/Metadata призначає за підтвердженими в цьому VMware стенді NSID 2/3. Розміщення Pod на правильному вузлі перевіряється через Kubernetes Downward API `spec.nodeName`. `generate_portworx_spec.py` бере live discovery JSON і формує per-node YAML з `forceUseDisks=false`, `useAll=false`. Scanner namespace видаляється після збору результатів.

За документацією Portworx, `useAll=true` використовує available unformatted/unpartitioned devices; `forceUseDisks=true` може використовувати диск з filesystem і може його очистити. Central також має checkbox для unmounted drives з partition/filesystem. Наш flow навмисно відмовляється від таких дисків і не встановлює `forceUseDisks`.


### Зміни v1.5 (2026-12-26)

- Виправлено live NVMe scanner: у v1.4 `wipefs --no-act` завершувався `Operation not permitted`, оскільки container RuntimeDefault seccomp/device policy блокували read-only probing host block device.
- Тимчасовий scanner Pod тепер має `privileged: true` лише на час інвентаризації; `hostPID`, `hostNetwork` та ServiceAccount token вимкнені, host `/`, `/dev`, `/proc`, `/sys` mounts — read-only, root filesystem контейнера — read-only. Скрипт не викликає `wipefs -a`, `mkfs`, `pvcreate` або команд запису.
- Покращено очікування scanner Pod: якщо контейнер завершується зі статусом `Failed`, скрипт одразу збирає diagnostics замість очікування повного timeout.
- Саме provisioning залишається двічі підтверджуваним; scanner не змінює block devices і не застосовує StorageCluster.


### Зміни v1.6 (2026-12-27)

- Headlamp більше не публікується напряму через NodePort. Helm Service переведено на `ClusterIP`; зовнішній доступ надає лише Nginx Basic Auth proxy на NodePort `30080`.
- `headlamp` тепер налаштовує `config.unsafeUseServiceAccountToken: true`, щоб після Basic Auth не вимагався окремий Kubernetes token. Headlamp використовує ServiceAccount свого Pod.
- Додано інтерактивне створення bcrypt-користувача `vmadmin`, локальне зберігання хешу з root-only правами та Kubernetes Secret `headlamp-basic-auth`. Під час оновлення імпортується наявний `/home/tron/.headlamp-auth/.htpasswd`, якщо він є.
- Додано Nginx Deployment/Service/ConfigMap; Nginx працює непривілейовано, без token і з read-only root filesystem. Усі тимчасові каталоги спрямовані до `/tmp`.
- Додано команду `headlamp-password` для ротації пароля; NodePort доступ обмежується management subnet `10.0.0.0/24`.
- README і Runbook оновлено з поясненням спільних `cluster-admin` прав та обмеження Basic Auth поверх HTTP.


### Зміни v1.7 (2026-12-30)

- Додано окремий `04-kube-ovn-networking.sh`; базові скрипти `01`–`03` не перетворювалися на монолітний bootstrap.
- Додано Multus Thick Plugin v4.3.1, Kube-OVN v1.16.15 Chart v2, secondary CNI mode, OVS та Geneve через `bond-cluster`.
- Додано шаблони `kube-ovn-values.yaml`, приватної `vm-net-01` і тимчасових тестових Pods.
- Перевірено OVN Central 3/3, OVS `br-int` та Geneve peer interfaces на трьох вузлах; `vm-net-01` має `private=true`, `Ready=True`; міжвузловий ping пройшов 5/5 без втрат.
- Headlamp показує NAD `vm-net-01` у формі створення VM; створення/запуск VM через цю мережу залишається наступним етапом.
