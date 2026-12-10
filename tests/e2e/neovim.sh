#!/usr/bin/env bash
# Shared by both Ubuntu E2E environments.
resolve_nvim_artifact() {
	local machine="${1:-$(uname -m)}"
	case "${machine}" in
		x86_64 | amd64)
			LAZYVCS_NVIM_ASSET=nvim-linux-x86_64.tar.gz
			LAZYVCS_NVIM_CHECKSUM=c5729f72f4e1928b5a986237f6b9e0751471724734389c3d6110dab857a805a0
			;;
		aarch64 | arm64)
			LAZYVCS_NVIM_ASSET=nvim-linux-arm64.tar.gz
			LAZYVCS_NVIM_CHECKSUM=2b7008f7f7dbf794b5d9e9a21422d629b4e46df98954b67eca1e0700c21f98b8
			;;
		*) printf 'Unsupported Neovim architecture: %s\n' "${machine}" >&2; return 1 ;;
	esac
	if [ "${NVIM_SHA256-auto}" != auto ]; then
		LAZYVCS_NVIM_CHECKSUM="${NVIM_SHA256}"
	elif [ "${NVIM_VERSION}" != v0.13.0 ]; then
		printf 'Set NVIM_SHA256 for %s (empty only for an unpinned canary)\n' "${NVIM_VERSION}" >&2
		return 1
	fi
}

install_nvim() {
	resolve_nvim_artifact "$(uname -m)" || return
	local base="https://github.com/neovim/neovim/releases/download/${NVIM_VERSION}"
	local archive=/tmp/nvim.tar.gz
	curl --fail --location --retry 5 --retry-all-errors --silent --show-error \
		"${base}/${LAZYVCS_NVIM_ASSET}" -o "${archive}" || return
	if [ -n "${LAZYVCS_NVIM_CHECKSUM}" ]; then
		printf '%s  %s\n' "${LAZYVCS_NVIM_CHECKSUM}" "${archive}" | sha256sum --check - || return
	fi
	mkdir -p /opt/nvim
	tar -C /opt/nvim --strip-components=1 -xzf "${archive}"
	ln -sf /opt/nvim/bin/nvim /usr/local/bin/nvim
	nvim --version | sed -n '1,3p'
}
