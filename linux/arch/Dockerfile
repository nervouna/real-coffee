FROM docker.io/library/archlinux:base-20261220.0.641360@sha256:4d20337386fe97f8da4f9815250ea19adbb813db31a8e2cf47d9c8dceefd6c7b AS desktop
RUN printf '%s\n' 'Server = https://archive.archlinux.org/repos/2026/12/25/$repo/os/$arch' > /etc/pacman.d/mirrorlist && \
    pacman -Syy --noconfirm && \
    printf '%s\n' \
        '91045760f409b5f832b76326c4d25202632034a71e8ed41b417aed7ae6005982  /var/lib/pacman/sync/core.db' \
        '002991e84bb07e7876c08e615ca05f1c7da957e4f917ddd60bed708f9d1a7fc5  /var/lib/pacman/sync/extra.db' | sha256sum -c - && \
    pacman -Su --needed --noconfirm gtk4 dbus sway python-gobject desktop-file-utils && \
    groupadd --gid 10002 preview && useradd --uid 10002 --gid preview --no-create-home preview && \
    install -d -m700 -o preview -g preview /home/preview && \
    dbus-uuidgen > /etc/machine-id
COPY --chmod=0444 lifecycle.py smoke.py /opt/check/

FROM desktop AS builder
RUN pacman -S --needed --noconfirm base-devel rust && \
    groupadd --gid 10001 builder && useradd --uid 10001 --gid builder --no-create-home builder && \
    install -d -o builder -g builder /home/builder /home/builder/package /output
COPY --chown=builder:builder source.tar PKGBUILD /home/builder/package/
USER builder
ENV HOME=/home/builder
WORKDIR /home/builder/package
RUN mkdir fetch && tar -xf source.tar -C fetch && \
    cargo fetch --locked --target x86_64-unknown-linux-gnu --manifest-path fetch/linux/Cargo.toml && \
    rm -rf fetch
