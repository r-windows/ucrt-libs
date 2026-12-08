#!/bin/bash
cd "$(dirname "$0")"
source 'ci-library.sh'
mkdir artifacts
mkdir sourcepkg

# https://github.com/msys2/msys2-autobuild/issues/62
# https://github.com/lazka/msys2-autobuild/commit/42c04bf2231afafc000d06fe6360258d83c30ed7
if [ "$MINGW_ARCH" == "clangarm64" ]; then
  mkdir -p /etc/pacman.d/hooks
  touch /etc/pacman.d/hooks/texinfo-install.hook
  touch /etc/pacman.d/hooks/texinfo-remove.hook
fi

# Enable custom -next repos (this will break msys2 toolchains that use dll's)
cp -f pacman.conf /etc/pacman.conf
pacman --noconfirm -Scc
pacman --noconfirm -Sy

# Extract only files under $2 (default: bin dir) from an upstream msys2 package,
# without registering the package, so we get its DLLs but not its headers/libs.
extract_upstream_files() {
  local pkgfile
  pacman --noconfirm -Sddw "$MINGW_ARCH/${MINGW_PACKAGE_PREFIX}-$1"
  pkgfile=$(basename $(pacman -Sddp "$MINGW_ARCH/${MINGW_PACKAGE_PREFIX}-$1"))
  echo "Extracting ${2:-${MINGW_ARCH}/bin} from ${pkgfile}"
  tar -xvf "/var/cache/pacman/pkg/${pkgfile}" -C / "${2:-${MINGW_ARCH}/bin}"
}

# On ucrt64, install upstream gcc-libs first (without deps), so that the toolchain
# does not pull in upstream libgomp, whose static libs conflict with our pinned gcc.
# On clang, gcc-libs is provided by our pinned libc++ which must come with its deps.
if [ "$MINGW_ARCH" == "ucrt64" ]; then
  pacman --noconfirm --needed -Sdd ${MINGW_PACKAGE_PREFIX}-{gcc-libs,libwinpthread}
fi

# Downgrades to be compatible with rtools
pacman --noconfirm --needed -S patch make unzip pactoys
pacman --noconfirm -S ${MINGW_PACKAGE_PREFIX}-{cc,libtre,pkgconf,xz,winpthreads-git,headers-git,crt}

# Some upstream DLL files
pacman --noconfirm --needed -Sdd ${MINGW_PACKAGE_PREFIX}-{gcc-libs,libwinpthread}

# Upstream binutils links to libz-1.dll (zlib >= 1.4). Until our own zlib in
# ${MINGW_ARCH}-libs provides that DLL, take it from the upstream zlib package.
zlibpkg=$(basename $(pacman -Sddp ${MINGW_PACKAGE_PREFIX}-zlib))
pacman --noconfirm -Sddw ${MINGW_PACKAGE_PREFIX}-zlib
if ! tar -tf "/var/cache/pacman/pkg/${zlibpkg}" | grep -q "bin/libz-1.dll"; then
  extract_upstream_files zlib "${MINGW_ARCH}/bin/libz-1.dll"
fi
unset zlibpkg

# Upstream gcc-libs no longer ships libgomp-1.dll (split into libgomp package)
if [ "$MINGW_ARCH" == "ucrt64" ]; then
  extract_upstream_files libgomp "${MINGW_ARCH}/bin/libgomp-1.dll"
fi

# Avoid libssp dependency
sed -i 's/-Wp,-D_FORTIFY_SOURCE=2//g' /etc/makepkg_mingw.d/*.conf
sed -i 's/-fstack-protector-strong//g' /etc/makepkg_mingw.d/*.conf

# On clang we do not have a seprate gcc-libs and headers packages.
# However we may need a recent libc++.dll at build time, but we do not want the
# headers/static libs from the upstream msys2 package. So only extract its bin dir.
# Upstream has moved libc++.dll from libc++ into a separate libc++-runtime package.
if [ "$MINGW_ARCH" != "ucrt64" ]; then
  extract_upstream_files libc++-runtime
fi

# Initiate git
#git_config user.email 'ci@msys2.org'
#git_config user.name  'MSYS2 Continuous Integration'
#git remote add upstream 'https://github.com/r-windows/rtools-next'
#git fetch --quiet upstream

# Detect changed packages
list_commits  || failure 'Could not detect added commits'
list_packages || failure 'Could not detect changed files'
message 'Processing changes' "${commits[@]}"
test -z "${packages}" && success 'No changes in package recipes'
define_build_order || failure 'Could not determine build order'

# Only build toolchains for appropriate targets
if [ "$MINGW_ARCH" == "ucrt64" ]; then
  if [ "${packages}" == "mingw-w64-clang" ] || [ "${packages}" == "mingw-w64-libc++" ]; then
    success "Skipping ${packages} for $MINGW_ARCH"
  fi
else
  if [ "${packages}" == "mingw-w64-gcc" ]; then
    success "Skipping ${packages} for $MINGW_ARCH"
  fi
fi

# Build
message 'Building packages' "${packages[@]}"
execute 'Approving recipe quality' check_recipe_quality

# Force static linking (breaks normal msys2 installation!)
#export PKG_CONFIG="/${MINGW_ARCH}/bin/pkg-config --static"
#rm -fv /${MINGW_ARCH}/lib/*.dll.a

export PKGEXT='.pkg.tar.xz'
for package in "${packages[@]}"; do
    # Force static linking by removing import libs from deps
    #execute "Installing build dependencies for $package" makepkg-mingw -seoc --noconfirm
    #rm -fv /${MINGW_ARCH}/lib/*.dll.a

    execute 'Building binary' makepkg-mingw --noconfirm --noprogressbar --nocheck --skippgpcheck --syncdeps --rmdeps --cleanbuild
    #MINGW_ARCH=mingw64 execute 'Building source' makepkg-mingw --noconfirm --noprogressbar --skippgpcheck --allsource
    execute 'List output contents' ls -ltr
    execute 'Installing' yes:pacman --noprogressbar --upgrade --noconfirm --overwrite "${MINGW_PREFIX}/bin/libz-1.dll" *.pkg.tar.xz
    execute 'Checking Binaries' find ./pkg -regex ".*\.\(exe\|dll\|a\|pc\)"
    execute 'Copying binary package' mv *.pkg.tar.xz ../artifacts
    #execute 'Copying source package' mv *.src.tar.gz ../sourcepkg
    unset package
done

# Prepare for deploy
cd artifacts || success 'All packages built successfully'
execute 'Updating pacman repository index' create_pacman_repository "${PACMAN_REPOSITORY}"
execute 'Generating build references'  create_build_references  "${PACMAN_REPOSITORY}"
execute 'SHA-256 checksums' sha256sum *
success 'All artifacts built successfully'
