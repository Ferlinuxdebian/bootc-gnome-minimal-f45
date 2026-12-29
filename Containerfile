# Timestamp fixo para builds reproduzíveis: estabiliza o installtime/tid do
# rpmdb, a compilação do akmods e o initramfs gerado pelo dracut.
# Pode ser sobrescrito com: podman build --build-arg SOURCE_DATE_EPOCH=...
ARG SOURCE_DATE_EPOCH=1764038400

# Primeiro estágio: Construção dos módulos NVIDIA (akmods)
FROM quay.io/fedora/fedora-bootc:45 AS builder

ARG SOURCE_DATE_EPOCH

# Chave GPG oficial do negativo17, versionada em security/keys/.
# Fingerprint: 0C5D 0F47 0484 AE2F C40A 9B65 97F3 0089 93E8 909B
COPY security/keys/RPM-GPG-KEY-slaanesh /tmp/RPM-GPG-KEY-slaanesh

RUN export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH}" && \
    dnf5 -y upgrade 'kernel*' --refresh && \
    KERNEL_VERSION="$(rpm -q kernel-core --queryformat '%{VERSION}-%{RELEASE}.%{ARCH}')" && \
    dnf5 -y install "kernel-devel-${KERNEL_VERSION}" && \
    echo "cd037a2d00bd3126e808d53921e28ca7bafabc1834abd675d4ad4b5b4d850f49  /tmp/RPM-GPG-KEY-slaanesh" | sha256sum -c - && \
    rpm --import /tmp/RPM-GPG-KEY-slaanesh && \
    curl --fail --silent --show-error --location --retry 3 \
      --output /etc/yum.repos.d/fedora-nvidia-580.repo \
      https://negativo17.org/repos/fedora-nvidia-580.repo && \
    dnf5 install -y nvidia-driver nvidia-driver-cuda && \
    nvver="$(rpm -q --qf '%{VERSION}' nvidia-kmod-common)" && \
    kmodrpm="$(find /var/cache/akmods/nvidia -maxdepth 1 \
      -name "kmod-nvidia-${KERNEL_VERSION}-${nvver}-*.rpm" -print -quit 2>/dev/null || true)" && \
    if [ -z "$kmodrpm" ]; then \
      touch /tmp/akmods-start && \
      akmods --kernels "$KERNEL_VERSION" && \
      kmodrpm="$(find /var/cache/akmods/nvidia -maxdepth 1 \
        -name "kmod-nvidia-${KERNEL_VERSION}-*.rpm" -newer /tmp/akmods-start -print -quit 2>/dev/null || true)"; \
    fi && \
    if [ -z "$kmodrpm" ]; then \
      kmodrpm="$(find /var/cache/akmods/nvidia -maxdepth 1 \
        -name "kmod-nvidia-${KERNEL_VERSION}-*.rpm" -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -n1 | cut -d' ' -f2-)"; \
    fi && \
    test -n "$kmodrpm" && \
    mkdir -p /run/kmod-out && \
    cp "$kmodrpm" /run/kmod-out/

# Segundo estágio, imagem final com driver NVIDIA versão 580 Negativo17
FROM quay.io/fedora/fedora-bootc:45 AS final

ARG SOURCE_DATE_EPOCH

# Entradas usadas durante o build, antes dos passos pesados.
# 1) artefatos vindos do builder; 2) listas de pacotes.
COPY --from=builder /etc/yum.repos.d/fedora-nvidia-580.repo \
    /run/kmod-out/kmod-nvidia*.rpm \
    /run/build-inputs/
COPY config/nvidia/nvidia_packages \
    config/packages/pacotes_necessarios \
    config/packages/pacotes_desktop \
    security/keys/RPM-GPG-KEY-slaanesh \
    /run/build-inputs/

# 1. Configuração de repositórios e instalação de Kernel Extras + NVIDIA
# rpmkeys sai com 0 também para pacote não assinado, por isso cada pacote é
# conferido individualmente. Mantido o rpm -vi --nodeps para NÃO puxar
# dependências de compilação para a imagem final (sem --nosignature).
# Só o kernel é atualizado aqui: o restante da base já é entregue pela tag
# fedora-bootc:45 (reconstruída diariamente) e um "dnf upgrade" completo
# criaria uma camada grande e volátil, que o bootc upgrade teria de baixar
# de novo a cada atualização. Atualizar o kernel mantém o módulo akmods
# alinhado ao kernel usado no estágio builder.
RUN export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH}" && \
    mv /run/build-inputs/fedora-nvidia-580.repo /etc/yum.repos.d/ && \
    rpm --import /run/build-inputs/RPM-GPG-KEY-slaanesh && \
    dnf5 -y upgrade --refresh 'kernel*' && \
    kver="$(rpm -q kernel-core --queryformat '%{VERSION}-%{RELEASE}.%{ARCH}')" && \
    dnf5 -y install --setopt=tsflags=nodocs "kernel-modules-extra-${kver}" && \
    dnf5 download --destdir=/run/build-inputs nvidia-kmod-common nvidia-driver-cuda && \
    for pkg in /run/build-inputs/nvidia-kmod-common*.rpm /run/build-inputs/nvidia-driver-cuda*.rpm; do \
      LC_ALL=C rpmkeys --checksig "$pkg" | grep -q 'signatures OK' || \
        { echo "ERRO: pacote sem assinatura valida: $pkg"; exit 1; }; \
    done && \
    rpm -vi --nodeps /run/build-inputs/nvidia-kmod-common*.rpm /run/build-inputs/nvidia-driver-cuda*.rpm && \
    grep -v '^#' /run/build-inputs/nvidia_packages | tr '\n' ' ' | xargs dnf5 install --setopt=tsflags=nodocs -y && \
    dnf5 -y install /run/build-inputs/kmod-nvidia-*.rpm && \
    rm -rf /run/build-inputs/nvidia-kmod-common*.rpm /run/build-inputs/nvidia-driver-cuda*.rpm /run/build-inputs/kmod-nvidia-*.rpm && \
    dnf5 clean all && \
    rm -rf /var/lib/dnf/* /var/log/* /tmp/* /var/tmp/* && \
    find /var/cache -mindepth 1 -maxdepth 1 ! -name akmods -exec rm -rf {} +

# 2. Instalação mínima do GNOME
RUN export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH}" && \
    dnf5 install gnome-shell --setopt=tsflags=nodocs --setopt=install_weak_deps=False -y && \
    dnf5 clean all && \
    rm -rfv /var/lib/dnf/* /var/log/* /tmp/* /var/tmp/*

# 3. Instalação de pacotes adicionais
RUN export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH}" && \
    grep -v '^#' /run/build-inputs/pacotes_necessarios | tr '\n' ' ' | xargs dnf5 install --setopt=tsflags=nodocs -y && \
    grep -v '^#' /run/build-inputs/pacotes_desktop | tr '\n' ' ' | xargs dnf5 install --setopt=tsflags=nodocs -y && \
    dnf5 clean all && \
    rm -rfv /var/lib/dnf/* /var/log/* /tmp/* /var/tmp/*

# 4. Initramfs determinístico (após todos os pacotes e o kmod NVIDIA).
# Sem isso, o initramfs herdado da base muda a cada rebuild mesmo quando o
# kernel não muda, gerando ~140 MB de download por upgrade.
RUN export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH}" && \
    kver="$(rpm -q kernel-core --queryformat '%{VERSION}-%{RELEASE}.%{ARCH}')" && \
    dracut --force --reproducible --no-hostonly \
      --kver "$kver" "/usr/lib/modules/${kver}/initramfs.img" && \
    rm -rfv /var/log/* /tmp/* /var/tmp/*

# Configurações finais e política de assinatura.
# Ficam depois dos passos pesados para não invalidar o cache do NVIDIA/GNOME.
COPY config/ /run/build-inputs/config/
COPY security/ /run/build-inputs/security/

# 5. Isola arquivos voláteis da base em uma camada própria no rechunk.
# Eles mudam a cada rebuild da fedora-bootc (mesmo sem mudança de pacote) e,
# sem isso, invalidam a camada do initramfs (~146 MB). O rechunk
# (chunkah/rpm-ostree build-chunked-oci) respeita o xattr user.component;
# user.update-interval ajuda o chunkah a agrupar os voláteis (diários) juntos.
# O nevras.toml do libdnf5 muda a cada atualização real de pacote e, sem
# isolamento, invalidava uma camada de ~23 MB (13 components).
RUN for p in \
      /usr/lib/sysimage/rpm-ostree-base-db \
      /etc/pki/ca-trust/extracted/java/cacerts \
      /usr/share/rpm-ostree/treefile.json \
      /usr/lib/bootupd/updates/EFI.json \
      /usr/lib/bootupd/updates/BIOS.json \
      /usr/lib/sysimage/libdnf5/nevras.toml; do \
      if [ -e "$p" ]; then \
        setfattr -n user.component -v "base-volatil" "$p" || exit 1; \
        setfattr -n user.update-interval -v "daily" "$p" || exit 1; \
      else \
        echo "AVISO: caminho volátil não encontrado: $p"; \
      fi; \
    done

# 6. Configurações, links do sistema e política de assinatura
# Também remove o histórico do dnf5: os arquivos WAL/SHM mudam a cada build e
# invalidam uma camada inteira de ~52 MB. O bootc não usa esse histórico.
RUN test -f /run/build-inputs/security/cosign.pub || \
      { echo "ERRO: crie security/cosign.pub com 'cosign generate-key-pair'"; exit 1; } && \
    install -Dm644 /run/build-inputs/config/nvidia/10-nvidia-args.toml /usr/lib/bootc/kargs.d/10-nvidia-args.toml && \
    install -Dm644 /run/build-inputs/config/system/locale.conf /etc/locale.conf && \
    install -Dm644 /run/build-inputs/config/system/vconsole.conf /etc/vconsole.conf && \
    install -Dm644 /run/build-inputs/config/system/zram-generator.conf /etc/systemd/zram-generator.conf && \
    install -Dm644 /run/build-inputs/config/flatpak/flatpaks.preinstall /usr/share/flatpak/preinstall.d/flatpaks.preinstall && \
    install -Dm644 /run/build-inputs/config/systemd/post-install.service /usr/lib/systemd/system/post-install.service && \
    install -Dm644 /run/build-inputs/config/systemd/post-install.timer /usr/lib/systemd/system/post-install.timer && \
    install -Dm644 /run/build-inputs/security/policy.json /etc/containers/policy.json && \
    install -Dm644 /run/build-inputs/security/registries.d/ghcr.yaml /etc/containers/registries.d/ghcr.yaml && \
    install -Dm644 /run/build-inputs/security/cosign.pub /etc/pki/containers/bootc-gnome.pub && \
    mkdir -vp /var/opt /var/usrlocal && \
    rm -rfv /opt /usr/local && \
    ln -vrs /var/opt /opt && \
    ln -vrs /var/usrlocal /usr/local && \
    systemctl enable post-install.timer spice-vdagentd.service && \
    systemctl mask systemd-remount-fs.service akmods-keygen@akmods-keygen.service && \
    systemctl mask malcontent-timerd.service && \
    if command -v restorecon >/dev/null 2>&1; then restorecon -RFv /etc/containers /etc/pki/containers; fi && \
    rm -f /usr/lib/sysimage/libdnf5/transaction_history.sqlite* && \
    rm -rf /run/build-inputs /var/lib/dnf/* /var/log/* /tmp/* /var/tmp/* && \
    find /var/cache -mindepth 1 -maxdepth 1 ! -name akmods -exec rm -rf {} +

# 7. Validação do bootc
RUN bootc container lint
