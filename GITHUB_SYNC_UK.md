# Синхронізація Klever Lab з GitHub (Git Bash)

## Модель роботи

- GitHub `main` — узгоджена основна версія проєкту.
- Локальна копія на Windows — робоче місце для редагування через Git Bash.
- Зміни спочатку вносяться в окрему гілку, перевіряються локально й лише потім публікуються через Pull Request.
- Файли з лабораторних вузлів спочатку копіюються в робочу копію, переглядаються та перевіряються; напряму редагувати `main` на сервері не потрібно.

## Перший запуск у Git Bash

```bash
git --version
git config --global user.name "Pustovgarov"
git config --global user.email "pustovgarov@gmail.com"
mkdir -p "$HOME/source"
cd "$HOME/source"
git clone https://github.com/pustovgarov/vSAN-by-KubeVirt-Portworx.git
cd vSAN-by-KubeVirt-Portworx
git status --short --branch
```

Якщо репозиторій уже клонований, повторний `git clone` не потрібен. Перейдіть до наявної копії та перевірте її стан.

## Перехід зі старої пласкої структури на v1.7

Реліз v1.7 розміщує документацію в корені репозиторію, а скрипти й залежності — у `klever-k8s-redeploy/`. Не розпаковуйте реліз поверх робочої копії без staging-каталогу.

Спочатку перейдіть до репозиторію та переконайтеся, що ви не в `main`:

```bash
cd "$HOME/source/vSAN-by-KubeVirt-Portworx"
git status --short --branch
git branch --show-current
```

За потреби збережіть поточний diff окремим patch-файлом поза репозиторієм:

```bash
git diff > ../before-v1.7-migration.patch
```

Розпакуйте `Klever_Lab_v1.7_GitBash_Repository_Update.zip` у staging-каталог, а потім скопіюйте його вміст у корінь локального репозиторію:

```bash
mkdir -p ../v1.7-update
unzip -q "$HOME/Downloads/Klever_Lab_v1.7_GitBash_Repository_Update.zip" -d ../v1.7-update
cp -a ../v1.7-update/. .
```

Після копіювання приберіть застарілі файли пласкої структури попереднього комплекту (нові файли вже знаходяться в `klever-k8s-redeploy/` та `docs/`):

```bash
rm -f 01-k8s-01-control-plane.sh 02-k8s-02-worker.sh 03-k8s-03-worker.sh SHA256SUMS
rm -rf lib templates
rm -f Klever_K8s_Redeploy_3_Nodes_v1.6.zip
```

Переконайтеся, що виконувані біти скриптів встановлені (це особливо важливо після розпакування ZIP у Windows):

```bash
chmod +x klever-k8s-redeploy/*.sh
```

## Перевірка після імпорту

```bash
git status --short --branch
git diff --check
git diff --stat
for f in klever-k8s-redeploy/*.sh; do bash -n "$f" || exit 1; done
(cd klever-k8s-redeploy && sha256sum -c SHA256SUMS)
```

Перегляньте `git diff` і переконайтеся, що в коміт не потрапили kubeconfig, `/etc/kubernetes/admin.conf`, токени, паролі, приватні ключі, `.env`, локальні secrets або виводи з чутливими даними.

## Щоденний цикл роботи

Починайте з оновлення локальної `main`, а потім створюйте окрему гілку:

```bash
git switch main
git pull --ff-only origin main
git switch -c docs/short-description
```

Після редагування перевірте зміни та створіть коміт:

```bash
git status --short
git diff --check
git diff --stat
git diff
git add README.md README_UK.md GITHUB_SYNC_UK.md README_GITHUB_STRUCTURE.md .gitignore .gitattributes docs klever-k8s-redeploy
git diff --cached --check
git diff --cached --stat
git commit -m "docs: update Klever Lab documentation"
git push -u origin docs/short-description
```

Після `push` відкрийте Pull Request `docs/short-description` → `main`, перевірте diff і злийте його після перевірки. Не використовуйте `git push --force` для звичайної синхронізації.

## Публікація тегу релізу

Після merge до `main` перевірте, чи потрібний тег уже існує:

```bash
git tag --list v1.7
```

Якщо тег `v1.7` ще не існує та реліз готовий до публікації:

```bash
git tag -a v1.7 -m "Klever Lab v1.7 — Multus, Kube-OVN and private VM network"
git push origin v1.7
```

Не створюйте тег повторно, якщо він уже існує. ZIP redeploy-пакета та актуальні Runbook DOCX доцільно прикріплювати до GitHub Release як release assets. PDF за потреби експортуйте з Word перед публікацією.

## Актуальні Runbook-файли

У репозиторії зберігаються два незалежні Word-документи з незмінними назвами файлів:

- `docs/runbook/Klever_Kubernetes_KubeVirt_Portworx_Headlamp_Runbook_EN.docx`
- `docs/runbook/Klever_Kubernetes_KubeVirt_Portworx_Headlamp_Runbook_UK.docx`

Кожен кореневий README посилається лише на Runbook відповідною мовою. У назвах файлів і на титульних сторінках Runbook не використовується окремий номер редакції; фактичні версії програмних компонентів залишаються вказаними. PDF створюйте з Word за потреби; паралельні PDF-копії не підтримуються як основні файли репозиторію.

Під час заміни попередніх версійованих файлів видаліть старі шляхи з Git і додайте нові документи:

```bash
git rm --ignore-unmatch docs/runbook/Klever_Kubernetes_KubeVirt_Portworx_Headlamp_Runbook_EN_v1.10.docx
git rm --ignore-unmatch docs/runbook/Klever_Kubernetes_KubeVirt_Portworx_Headlamp_Runbook_UK_v1.10.docx
git rm --ignore-unmatch docs/runbook/Klever_Kubernetes_KubeVirt_Portworx_Headlamp_Runbook_UK_v1.10.pdf
git add docs/runbook/Klever_Kubernetes_KubeVirt_Portworx_Headlamp_Runbook_EN.docx
git add docs/runbook/Klever_Kubernetes_KubeVirt_Portworx_Headlamp_Runbook_UK.docx
```

## Ліцензія

Перед публічним використанням виберіть ліцензію свідомо. Відсутність LICENSE-файлу не надає автоматичного дозволу на повторне використання коду.
