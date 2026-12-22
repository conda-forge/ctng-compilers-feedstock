#!/bin/bash

set -ex

source ${RECIPE_DIR}/setup_compiler.sh

if [[ -d zlib2 ]]; then
  # Use custom configure, Makefile from gcc source
  rm zlib2/Makefile
  rm zlib2/Makefile.in
  rm zlib2/configure
  mv zlib/Makefile.in zlib2/
  mv zlib/configure zlib2/
  rm -rf zlib
  mv zlib2 zlib
fi

# ensure patch is applied
grep 'conda-forge:: allow' gcc/gcc.c*

GCC_CONFIGURE_OPTIONS=()

if [[ "$channel_targets" == *conda-forge* ]]; then
  GCC_CONFIGURE_OPTIONS+=(--with-pkgversion="conda-forge gcc ${gcc_version}-${PKG_BUILDNUM}")
  GCC_CONFIGURE_OPTIONS+=(--with-bugurl="https://github.com/conda-forge/ctng-compilers-feedstock/issues/new/choose")
fi

for ENV_TYPE in BUILD HOST TARGET; do
  for tool in addr2line ar as c++filt cc c++ dsymutil fc gcc g++ gfortran ld nm objcopy objdump ranlib readelf size strings strip; do
    tool_env=$(echo $tool | tr a-z-+ A-Z_X)
    if [[ "${ENV_TYPE}" != "HOST" ]]; then
      tool_env="${tool_env}_FOR_${ENV_TYPE}"
    fi
    if [[ "$tool" == "cc" ]]; then
       if [[ "${!ENV_TYPE}" == *darwin* && "${ENV_TYPE}" != "TARGET" ]]; then
         tool=clang
       else
         tool=gcc
       fi
    elif [[ "$tool" == "fc" ]]; then
       tool=gfortran
    elif [[ "$tool" == "c++" ]]; then
       if [[ "${!ENV_TYPE}" == *darwin* && "${ENV_TYPE}" != "TARGET" ]]; then
         tool=clang++
       else
         tool=g++
       fi
    elif [[ "${!ENV_TYPE}" != *darwin* && -f $BUILD_PREFIX/bin/${!ENV_TYPE}-gcc-${tool} ]]; then
       tool="gcc-${tool}"
    fi
    eval "export ${tool_env}=$BUILD_PREFIX/bin/${!ENV_TYPE}-$tool"
  done
done

if [[ "${TARGET}" == *mingw* ]]; then
  # do not expect ${prefix}/mingw symlink - this should be superceded by
  # 0005-Windows-Don-t-ignore-native-system-header-dir.patch .. but isn't!
  sed -i.bak 's#${prefix}/mingw/#${prefix}/${target}/sysroot/usr/#g' configure
  if [[ "$gcc_maj_ver" == "13" || "$gcc_maj_ver" == "14" ]]; then
    sed -i.bak "s#/mingw/#/usr/#g" gcc/config/i386/mingw32.h
  else
    sed -i.bak "s#/mingw/#/usr/#g" gcc/config/mingw/mingw32.h
  fi
else
  # prevent mingw patches from being archived in linux conda packages;
  # only on CI: unlike conda-build, rattler-build's RECIPE_DIR is the real
  # recipe directory, so this would delete files from a local checkout
  if [[ -n "${CI:-}" ]]; then
    rm -rf ${RECIPE_DIR}/patches/mingw
  fi
fi

if [[ "${BUILD}" == *darwin* ]]; then
  find ./ -name 'configure' -type f -exec sed -i -e 's/tmp_nm \-B/tmp_nm/g' {} \;
fi

if [[ "${TARGET}" != *darwin* ]]; then
  # prevent macos patches from being archived in linux conda packages
  # (CI-only, see the mingw case above)
  if [[ -n "${CI:-}" ]]; then
    rm -rf ${RECIPE_DIR}/patches/macos
  fi
fi

# workaround a bug in gcc build files when using external binutils
# and build != host == target
export gcc_cv_objdump=$OBJDUMP_FOR_TARGET

ls $BUILD_PREFIX/bin/

./contrib/download_prerequisites

for f in isl mpfr mpc/build-aux; do
  cp $BUILD_PREFIX/share/gnuconfig/config.* $f/
done

# workaround for https://gcc.gnu.org/bugzilla//show_bug.cgi?id=80196
if [[ "$gcc_version" == "11."* && "$build_platform" != "$target_platform" ]]; then
  sed -i.bak 's@-I$glibcxx_srcdir/libsupc++@-I$glibcxx_srcdir/libsupc++ -nostdinc++@g' libstdc++-v3/configure
fi

mkdir -p build
cd build

# We need to explicitly set the gxx include dir because previously
# with ct-ng, native build was not considered native because
# BUILD=HOST=x86_64-build_unknown-linux-gnu and TARGET=x86_64-conda-linux-gnu
# Depending on native or not, the include dir changes. Setting it explictly
# goes back to the original way.
# See https://github.com/gcc-mirror/gcc/blob/16e2427f50c208dfe07d07f18009969502c25dc8/gcc/configure.ac#L218

if [[ "$TARGET" == *linux* ]]; then
  GCC_CONFIGURE_OPTIONS+=(--enable-libsanitizer)
  GCC_CONFIGURE_OPTIONS+=(--enable-default-pie)
  GCC_CONFIGURE_OPTIONS+=(--enable-threads=posix)
  GCC_CONFIGURE_OPTIONS+=(--enable-__cxa_atexit)
fi

if [[ "${TARGET}" == *darwin* ]]; then
  GCC_CONFIGURE_OPTIONS+=(--with-sysroot=/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk)
  GCC_CONFIGURE_OPTIONS+=(--with-build-sysroot=${SDKROOT})
  GCC_CONFIGURE_OPTIONS+=(--enable-darwin-at-rpath)
  export gcc_cv_ld64_version=955.13
else
  GCC_CONFIGURE_OPTIONS+=(--with-sysroot=${PREFIX}/${TARGET}/sysroot)
  GCC_CONFIGURE_OPTIONS+=(--with-build-sysroot=${BUILD_PREFIX}/${TARGET}/sysroot)
  GCC_CONFIGURE_OPTIONS+=(--enable-plugin)
fi

if [[ "${cross_target_cxx_stdlib}" == "libcxx" ]]; then
  GCC_CONFIGURE_OPTIONS+=(--disable-libstdcxx)
fi

if [[ ! ("${BUILD}" == "${HOST}" && "${HOST}" != "${TARGET}") && "${TARGET}" != *darwin* ]]; then
  GCC_CONFIGURE_OPTIONS+=(--enable-lto)
fi

if [[ "${BUILD}" != "${HOST}" && "${HOST}" == *riscv64* ]]; then
  GCC_CONFIGURE_OPTIONS+=(--enable-link-serialization)
fi

if [[ "$TARGET" == *riscv64* ]]; then
  # According to discussions with core members, https://github.com/conda/governance/blob/main/meetings/archive/20260204-conda-ecosystem.md
  # we have decided to continue using the rv64gc architecture in GCC 15, 
  # and switch to the rva23u64 architecture in GCC 16 and later.
  # GCC 16 will support new profile representations, so we don't need to specify long extension names anymore.
  # Check if rocky has also moved to rva23u64 before enabling this.
  if [[ "${gcc_maj_ver:-0}" -ge 17 ]]; then
    exit 1
    #GCC_CONFIGURE_OPTIONS+=(--with-arch="rva23u64")
  else
    GCC_CONFIGURE_OPTIONS+=(--with-arch=rv64gc)
  fi
  GCC_CONFIGURE_OPTIONS+=(--with-abi=lp64d)
fi

if [[ "${HOST}" == *darwin* ]]; then
  # The compilers are not activated, so the usual conda LDFLAGS are missing.
  # Leave room in the headers for conda-build to change the rpaths.
  export LDFLAGS="${LDFLAGS:-} -Wl,-headerpad_max_install_names"
fi

../configure \
  --prefix="$PREFIX" \
  --with-slibdir="$PREFIX/lib" \
  --libdir="$PREFIX/lib" \
  --mandir="$PREFIX/share/man" \
  --build=$BUILD \
  --host=$HOST \
  --target=$TARGET \
  --program-prefix="${TARGET}-" \
  --enable-languages=c,c++,fortran,objc,obj-c++ \
  --enable-libgomp \
  --disable-libssp \
  --enable-libquadmath \
  --enable-libquadmath-support \
  --disable-nls \
  --disable-bootstrap \
  --disable-multilib \
  --enable-multiarch \
  --enable-long-long \
  --without-zstd \
  --with-native-system-header-dir=/usr/include \
  --with-gxx-include-dir="${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/include/c++" \
  --with-gxx-libcxx-include-dir="${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/../../../../include/c++/v1" \
  "${GCC_CONFIGURE_OPTIONS[@]}" || (cat config.log; false)

make -j${CPU_COUNT} || (cat ${TARGET}/libgomp/config.log; false)

###############################################################################
# Installation
#
# Everything is installed into one staging prefix. The package outputs in
# recipe.yaml select their files from it.
###############################################################################

set -o pipefail

make install

if [[ "${HOST}" == "${TARGET}" ]]; then
  # native compilers are installed as ${TARGET}-<name> as well, which becomes
  # ${TARGET}-${TARGET}-<name> with --program-prefix
  rm -f ${PREFIX}/bin/${TARGET}-${TARGET}-*
fi

# not packaged
rm -rf ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/include/objc
rm -f ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/libcaf_*
rm -f ${PREFIX}/libexec/gcc/${TARGET}/${gcc_version}/g++-mapper-server${EXEEXT}
# the static library is packaged in lib/gcc/${TARGET}/${gcc_version} only
rm -f ${PREFIX}/lib/libgfortran.{a,la}

# Install Runtime Library Exception
for f in gcc/RUNTIME.LIBRARY.EXCEPTION \
         gcc-fortran/RUNTIME.LIBRARY.EXCEPTION \
         gcc-libs/RUNTIME.LIBRARY.EXCEPTION \
         gcc-libs/RUNTIME.LIBRARY.EXCEPTION.gomp_copy \
         libstdc++/RUNTIME.LIBRARY.EXCEPTION \
         libgfortran/RUNTIME.LIBRARY.EXCEPTION; do
  install -Dm644 ${SRC_DIR}/COPYING.RUNTIME ${PREFIX}/share/licenses/${f}
done

# --- libgcc-devel ---

# Copy (not move): ${PREFIX}/lib/libgcc_s* has to stay in place for the libgcc
# output while the copies in ${PREFIX}/lib/gcc/TARGET/gcc_version go into
# libgcc-devel (for cross-compilers the leftovers in ${PREFIX}/lib are simply
# not packaged).
if [[ "${TARGET}" == *linux* ]]; then
  cp -a ${PREFIX}/lib/libgcc_s.so* ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}
  # only for GCC 16+
  cp -a ${PREFIX}/lib/libgcc_s_asneeded.so* ${PREFIX}/lib/gcc/${TARGET}/${gcc_version} || true
elif [[ "${TARGET}" == *darwin* ]]; then
  cp -a ${PREFIX}/lib/libgcc_s*.dylib ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}
else
  # import library, not static library
  mv ${PREFIX}/lib/libgcc_s.a ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/
  if [[ "${HOST}" == "${TARGET}" ]]; then
    mv ${PREFIX}/lib/libgcc_s*.dll ${PREFIX}/bin/
  else
    rm ${PREFIX}/lib/libgcc_s*.dll || true
  fi
fi

# --- libstdcxx-devel ---

if [[ "${cross_target_cxx_stdlib}" == "libstdcxx" ]]; then
  if [[ "${HOST}" == "${TARGET}" ]]; then
    # Copy (not move): the runtime library in ${PREFIX}/lib (and the DLLs in
    # ${PREFIX}/bin) has to stay in place for the libstdcxx output.
    cp -a ${PREFIX}/lib/lib{std,sup}c++*.a ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/
    if [[ "${TARGET}" == *linux* ]]; then
      # not libstdc++.so.*-gdb.py, which belongs to gxx_impl
      cp -a ${PREFIX}/lib/libstdc++.so ${PREFIX}/lib/libstdc++.so.*[0-9] ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/
    fi
  else
    mv ${PREFIX}/${TARGET}/lib/lib{std,sup}c++*.a ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/
    if [[ "${TARGET}" == *linux* ]]; then
      mv ${PREFIX}/${TARGET}/lib/libstdc++.so ${PREFIX}/${TARGET}/lib/libstdc++.so.*[0-9] ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/
    fi
  fi
fi

# --- gcc_impl ---

_libdir=libexec/gcc/${TARGET}/${PKG_VERSION}

if [[ -f "${PREFIX}/${_libdir}/liblto_plugin.so" ]]; then
  mkdir -p ${PREFIX}/lib/bfd-plugins
  ln -sf "${PREFIX}/${_libdir}/liblto_plugin.so" "${PREFIX}/lib/bfd-plugins/${TARGET}-liblto_plugin.so"
fi

# install PIC version of libiberty
if [[ "${TARGET}" != *mingw* ]]; then
  install -m644 libiberty/pic/libiberty.a ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}
else
  install -m644 libiberty/libiberty.a ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}
fi

# many packages expect this symlink
[[ -f ${PREFIX}/bin/${TARGET}-cc${EXEEXT} ]] && rm ${PREFIX}/bin/${TARGET}-cc${EXEEXT}
pushd ${PREFIX}/bin
  if [[ "${HOST}" != *mingw* ]]; then
    ln -s ${TARGET}-gcc${EXEEXT} ${TARGET}-cc${EXEEXT}
  else
    cp ${TARGET}-gcc${EXEEXT} ${TARGET}-cc${EXEEXT}
  fi
popd

# POSIX conformance launcher scripts for c89 and c99
cat > ${PREFIX}/bin/${TARGET}-c89${EXEEXT} <<"EOF"
#!/bin/sh
fl="-std=c89"
for opt; do
  case "$opt" in
    -ansi|-std=c89|-std=iso9899:1990) fl="";;
    -std=*) echo "`basename $0` called with non ANSI/ISO C option $opt" >&2
      exit 1;;
  esac
done
exec ${TARGET}-c89${EXEEXT} $fl ${1+"$@"}
EOF

cat > ${PREFIX}/bin/${TARGET}-c99${EXEEXT} <<"EOF"
#!/bin/sh
fl="-std=c99"
for opt; do
  case "$opt" in
    -std=c99|-std=iso9899:1999) fl="";;
    -std=*) echo "`basename $0` called with non ISO C99 option $opt" >&2
      exit 1;;
  esac
done
exec ${TARGET}-c99${EXEEXT} $fl ${1+"$@"}
EOF

chmod 755 ${PREFIX}/bin/${TARGET}-c{8,9}9${EXEEXT}

rm ${PREFIX}/bin/${TARGET}-gcc-${PKG_VERSION}${EXEEXT}

# generate specfile so that we can patch loader link path
# link_libgcc should have the gcc's own libraries by default (-R)
# so that LD_LIBRARY_PATH isn't required for basic libraries.
#
# GF method here to create specs file and edit it.  The other methods
# tried had no effect on the result.  including:
#   setting LINK_LIBGCC_SPECS on configure
#   setting LINK_LIBGCC_SPECS on make
#   setting LINK_LIBGCC_SPECS in gcc/Makefile
specdir=$PREFIX/lib/gcc/$TARGET/${gcc_version}
cp ${SRC_DIR}/build/gcc/specs $specdir/specs
cat $specdir/specs

# make a copy of the specs without our additions so that people can choose not to use them
# by passing -specs=builtin.specs
cp $specdir/specs $specdir/builtin.specs

# modify the default specs to only have %include_noerr that includes an optional conda.specs
# package installable via the conda-gcc-specs package where conda.specs (for ${TARGET}
# == ${HOST}) will add the minimal set of flags for the 'native' toolchains to be useable
# without anything additional set in the enviornment or extra cmdline args.
echo  "%include_noerr <conda.specs>" >> $specdir/specs

# We use double quotes here because we want $PREFIX and $TARGET to be expanded at build time
#   and recorded in the specs file.  It will undergo a prefix replacement when our compiler
#   package is installed.
if [[ "${TARGET}" == *linux* ]]; then
  sed -i.bak "/\*link_command:/,+1 s+%.*+& %{!static:-rpath ${PREFIX}/lib}+" $specdir/specs
elif [[ "${TARGET}" == *darwin* ]]; then
  sed -i.bak "s#@loader_path#${PREFIX}/lib#g" $specdir/specs
fi
rm -f $specdir/specs.bak

if [[ "${HOST}" == "${TARGET}" ]]; then
  if [[ "${TARGET}" == *darwin* ]]; then
    rm -rf ${PREFIX}/lib/libgomp.*dylib
    rm -rf ${PREFIX}/lib/libgomp.a
  fi
  # linker script (only for GCC 16+) that every link by gcc uses; only the
  # compiler needs it, so don't leave it in ${PREFIX}/lib with libgcc's libraries
  if [[ -f "${PREFIX}/lib/libatomic_asneeded.so" ]]; then
    mv ${PREFIX}/lib/libatomic_asneeded.so ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/
  fi
  # making these this way so conda build doesn't muck with them
  pushd ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/
    if [[ "${TARGET}" == *darwin* ]]; then
      ln -sf ../../../libomp.dylib libgomp.dylib
    fi
    for name in atomic gomp cc1 itm quadmath {a,hwa,l,t,ub}san; do
      [ -e "${PREFIX}/lib/lib${name}${SHLIB_EXT}" ] || continue
      ln -s ../../../lib${name}${SHLIB_EXT} lib${name}${SHLIB_EXT}
    done
  popd
else
  # no libtool files
  find ${PREFIX}/lib -name "*\.la" -exec rm -rf {} \;
  if [[ "${TARGET}" == *darwin* ]]; then
    rm -rf ${PREFIX}/${TARGET}/lib/libgomp.*dylib
    rm -rf ${PREFIX}/${TARGET}/lib/libgomp.a
  fi
  find ${PREFIX}/share/info -name "*.info" ! -name gfortran.info -delete
  # TODO: create a TBD file libgomp.tbd that re-exports libomp.dylib
  # and remove libgomp.dylib symlink from _openmp_mutex
  for name in atomic atomic_asneeded gomp cc1 itm quadmath {a,hwa,l,t,ub}san; do
    if [[ -f "${PREFIX}/${TARGET}/lib/lib${name}.so" ]]; then
      mv ${PREFIX}/${TARGET}/lib/lib${name}.so* ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/ || true
    fi
    if [[ -f "${PREFIX}/${TARGET}/lib/lib${name}.dylib" ]]; then
      mv ${PREFIX}/${TARGET}/lib/lib${name}.*dylib ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/ || true
    fi
  done
fi

mkdir -p ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/
for name in atomic atomic_asneeded gomp itm quadmath {a,hwa,l,t,ub}san; do
  if [[ "${HOST}" == *mingw* && "${name}" == "atomic_asneeded" ]]; then
    # libatomic_asneeded.a (only for v16+) is a symlink itself,
    # which causes downstream issues on windows; delete it
    rm ${PREFIX}/lib/lib${name}.a || true
  fi
  # depending on the order of iteration (and thus file moves), symlinks from one lib to another
  # (e.g. libatomic_asneeded.a -> libatomic.a) might not be valid; allow broken symlinks with -L
  if [[ -e "${PREFIX}/lib/lib${name}.a" || -L "${PREFIX}/lib/lib${name}.a" ]]; then
   cp -a ${PREFIX}/lib/lib${name}.*a ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/
   # keep the mingw import libraries (*.dll.a) in place: they belong to the
   # libgcc/libgomp runtime outputs, which select their files from the same
   # staging prefix as this output
   find ${PREFIX}/lib -maxdepth 1 -name "lib${name}.*a" ! -name "*.dll.a" -delete
  fi
  if [[ -e "${PREFIX}/${TARGET}/lib/lib${name}.a" || -L "${PREFIX}/${TARGET}/lib/lib${name}.a" ]]; then
   mv ${PREFIX}/${TARGET}/lib/lib${name}.*a ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/
  fi
done

for f in ${PREFIX}/lib/*.spec; do
  [ -e "$f" ] || continue
  mv $f ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/$(basename $f)
done
for f in ${PREFIX}/${TARGET}/lib/*.spec; do
  [ -e "$f" ] || continue
  mv $f ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/$(basename $f)
done
if [[ "${TARGET}" == *linux* ]]; then
  # sanitizer preinit files
  for f in ${PREFIX}/lib/*.o; do
    [ -e "$f" ] || continue
    mv $f ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/$(basename $f)
  done
  for f in ${PREFIX}/${TARGET}/lib/*.o; do
    [ -e "$f" ] || continue
    mv $f ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/$(basename $f)
  done
fi
rm -f ${PREFIX}/share/info/dir

mkdir -p ${PREFIX}/libexec/gcc/${TARGET}/${gcc_version}
if [[ "${TARGET}" == *darwin* ]]; then
  TOOLS="ar as c++filt ld nm ranlib size strings strip"
elif [[ "${TARGET}" == *linux* ]]; then
  TOOLS="addr2line ar c++filt elfedit ld nm objcopy objdump ranlib readelf size strings strip"
elif [[ "${TARGET}" == *mingw* ]]; then
  TOOLS=""
  #TOOLS="addr2line ar c++filt elfedit ld nm objcopy objdump ranlib readelf size strings strip dlltool dllwrap windmc windres"
fi

for f in ${TOOLS}; do
  ln -sf ${PREFIX}/bin/${TARGET}-${f} ${PREFIX}/libexec/gcc/${TARGET}/${gcc_version}/${f}
done

if [[ "${TARGET}" == *darwin* ]]; then
  # stdio.h from the SDK is vendored and "fixed" here, but we need to allow
  # using different SDKs
  rm -f ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/include-fixed/stdio.h
  # same here, but we need to support __FLT_EVAL_METHOD__=16 on older SDKs
  cp ${RECIPE_DIR}/include-fixed-math.h ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/include-fixed/math.h
fi

# --- gfortran_impl ---

pushd ${PREFIX}/bin
  if [[ "${HOST}" != *mingw* ]]; then
    ln -sf ${TARGET}-gfortran${EXEEXT} ${TARGET}-f95${EXEEXT}
  else
    cp ${TARGET}-gfortran${EXEEXT} ${TARGET}-f95${EXEEXT}
  fi
popd

if [[ "${HOST}" == "${TARGET}" ]]; then
  if [[ ${TARGET} == *linux* ]]; then
    ln -sf ${PREFIX}/lib/libgfortran.so ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/libgfortran.so
  elif [[ ${TARGET} == *darwin* ]]; then
    ln -sf ${PREFIX}/lib/libgfortran.dylib ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/libgfortran.dylib
  fi
else
  if [[ ${TARGET} == *linux* ]]; then
    cp -f -P ${SRC_DIR}/build/${TARGET}/libgfortran/.libs/libgfortran*.so* ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/
  elif [[ ${TARGET} == *darwin* ]]; then
    cp -f -P ${SRC_DIR}/build/${TARGET}/libgfortran/.libs/libgfortran*.dylib ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/
  fi
fi
cp -f -P ${SRC_DIR}/build/${TARGET}/libgfortran/.libs/libgfortran.*a ${PREFIX}/lib/gcc/${TARGET}/${gcc_version}/

# --- strip ---

set +x
# Strip executables, we may want to install to a different prefix
# and strip in there so that we do not change files that are not
# part of this package.
pushd ${PREFIX}
  _files=$(find bin libexec -type f -not -name '*.dll')
  for _file in ${_files}; do
    _type="$( file "${_file}" | cut -d ' ' -f 2- )"
    case "${_type}" in
      *script*executable*)
      ;;
      *executable*)
        ${BUILD_PREFIX}/bin/${HOST}-strip ${STRIP_ARGS} -v "${_file}" || :
      ;;
    esac
  done
popd

set -x

# --- _openmp_mutex, conda-gcc-specs, gcc, gxx and gfortran, native only ---

if [[ "${HOST}" == "${TARGET}" ]]; then
  if [[ "${TARGET}" == *linux* ]]; then
    # SONAME symlink packaged by _openmp_mutex
    ln -sf libgomp.so.${libgomp_ver} ${PREFIX}/lib/libgomp.so.${libgomp_ver:0:1}
  fi

  install -m644 gcc/specs $specdir/conda.specs

  # Add specs when we're not cross compiling so that the toolchain works more like a system
  # toolchain (i.e. conda installed libs can be #include <>'d and linked without adding any
  # cmdline args or FLAGS and likewise the assumptions we have about rpath are built in)
  #
  # THIS IS INTENDED as a safety net for casual users who just want the native toolchain to work.
  # It is not to be relied on by conda-forge package recipes and best practice is still to set the
  # appropriate FLAGS vars (either via compiler activation scripts or explicitly in the recipe)
  #
  # We use double quotes here because we want $PREFIX and $TARGET to be expanded at build time
  #   and recorded in the specs file.  It will undergo a prefix replacement when our compiler
  #   package is installed.
  if [[ "$TARGET" == *linux* ]]; then
    NEW_LINK="%{\!static:-rpath ${PREFIX}/lib -rpath-link ${PREFIX}/lib} -L ${PREFIX}/lib/stubs -L ${PREFIX}/lib"
    sed -i.bak "/\*link_command:/,+1 s+%.*+& ${NEW_LINK}+" $specdir/conda.specs
  elif [[ "$TARGET" == *mingw* ]]; then
    NEW_LINK="-L ${PREFIX}/lib"
    sed -i.bak "/\*link_command:/,+1 s+%.*+& ${NEW_LINK}+" $specdir/conda.specs
  elif [[ "$TARGET" == *darwin* ]]; then
    NEW_LINK="%{\!static:-rpath ${PREFIX}/lib} -L ${PREFIX}/lib"
    sed -i.bak "/\*link_command:/,+1 s+%\(.*\)\}\}\}\}\}\}\}\}\}\}+%\1\}\}\} ${NEW_LINK}\}\}\}\}\}\}\}+" $specdir/conda.specs
    sed -i.bak "s+@loader_path+${PREFIX}/lib+g" $specdir/conda.specs
  fi
  if [[ "${TARGET}" == *linux* ]]; then
    # put -disable-new-dtags at the front of the cmdline so that user provided -enable-new-dtags (in %l) can  override it
    sed -i.bak "/\*link_command:/,+1 s+%(linker)+& -disable-new-dtags +" $specdir/conda.specs
  fi
  # use -idirafter to put the conda "system" includes where /usr/local/include would typically go
  # in a system-packaged non-cross compiler. The order when using the system-linux-sysroot is
  #   1. user passed -I
  #   2. user passed -isystem
  #   3. <PREFIX>/include
  #   4. <SYSROOT>/usr/local/include
  #   5. <SYSROOT>/usr/include
  sed -i.bak "/\*cpp_options:/,+1 s+%.*+& -isystem ${PREFIX}/include+" $specdir/conda.specs
  # cc1_options also get used for cc1plus... at least in 11.2.0
  sed -i.bak "/\*cc1_options:/,+1 s+%.*+& -isystem ${PREFIX}/include+" $specdir/conda.specs

  rm $specdir/conda.specs.bak

  if [[ "${HOST}" == *mingw* ]]; then
    symlink_or_copy="cp"
  else
    symlink_or_copy="ln -sf"
  fi

  TOOLS="gcc gcc-ar gcc-nm gcc-ranlib gcov gcov-dump gcov-tool g++ gfortran"
  if [[ "${HOST}" != *darwin* ]]; then
    TOOLS="${TOOLS} cc cpp c++"
  fi
  for tool in ${TOOLS}; do
    $symlink_or_copy ${PREFIX}/bin/${TARGET}-${tool}${EXEEXT} ${PREFIX}/bin/${tool}${EXEEXT}
    # `man gcc` etc. belong to the packages with the un-prefixed tools
    if [[ -f ${PREFIX}/share/man/man1/${TARGET}-${tool}.1 ]]; then
      $symlink_or_copy ${PREFIX}/share/man/man1/${TARGET}-${tool}.1 ${PREFIX}/share/man/man1/${tool}.1
    fi
  done
fi

# symlinks to lib created in setup_compiler.sh
rm -rf ${PREFIX}/lib64
rm -rf ${PREFIX}/${TARGET}/lib64
