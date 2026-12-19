#!/bin/sh
set -e

. "$SCRIPTPREFIX/lib.sh"

: ${ARCH=$(uname -m)}

ip4int=$(route -4 get default >/dev/null 2>&1 | awk '/interface: / {print $2}')
ip6int=$(route -6 get default >/dev/null 2>&1 | awk '/interface: / {print $2}')
ip4guess=$(ifconfig ${ip4int} | awk '/inet / && !/127.0/ {print $2}' | head -n 1)
ip6guess=$(ifconfig ${ip6int} | awk '/inet6 / && !/(fe80| ::1)/ {print $2}' | head -n 1)

show_help() {
cat <<HELP
usage: mkjail create [-b | -B] [-j JAILNAME] [-a ARCH] [-v VERSION] [-f FLAVOUR] [-s "SETS"]

        -a Architecture (i386, amd64, etc)
	-b Install the base system with pkgbase (bsdinstall pkgbase),
	   as PKGBASE="yes" in mkjail.conf does. Needs FreeBSD 15.0 or later.
	-B Install the base system from release tarballs, overriding
	   PKGBASE="yes" in mkjail.conf. Use this for releases before 15.0.
	-f Flavour (copy in files after creation)
	-h View this help
	-j Jail name
	-s Sets: "base lib32"
	-v Version of jail (9.3-RELEASE, 10.1-RELEASE, etc)

mkjail.sh: 2019, feld@FreeBSD.org
           2026, dvl@FreeBSD.org
           2026, zi@FreeBSD.org

HELP
}

exit_opts_req() {
    echo "Both -j and -v must be specified." >&2
    echo ""
    show_help
    exit 1
}


# option parsing has to happen below the show_help
# shift to skip the first argument or getopts loses its mind
shift
while getopts "a:bBf:hj:v:s:" opt; do
    case ${opt} in
        a)  ARCH=${OPTARG}
            ;;
        b)  PKGBASE="yes"
            ;;
        B)  PKGBASE="no"
            ;;
        f)  fflag=1; FLAVOUR=${OPTARG}
            ;;
        h)
            show_help
            exit 0
            ;;
        j)  jflag=1; JAILNAME=${OPTARG}
            ;;
        s)  sflag=1; SETS=${OPTARG}
            ;;
        v)  vflag=1; VERSION=${OPTARG}
            ;;
    esac
done

shift $(($OPTIND - 1))

if [ -z $jflag ]
then
    exit_opts_req
fi

if [ -z $vflag ]
then
    exit_opts_req
fi

_init() {
    # From mkjail.conf
    #   ZPOOL
    #   JAILDATASET
    #   JAILROOT

    create_zfs_dataset "$ZPOOL/$JAILDATASET" "$JAILROOT"
}

# The dataset this run creates. If the base install fails after the
# dataset exists, _report_leftover says so: it is left in place, and a
# new attempt with the same jail name stops at "dataset already exists"
# until it is removed.
DATASET="${ZPOOL}/${JAILDATASET}/${JAILNAME}"
created=0
installed=0

# Temporary files for bsdinstall, only used for pkgbase installs.
WORKDIR=""

_on_exit() {
    if [ -n "${WORKDIR}" ]; then
        rm -rf "${WORKDIR}"
    fi
    _report_leftover
}

_report_leftover() {
    if [ "${created}" = 1 ] && [ "${installed}" != 1 ]; then
        cat >&2 <<LEFTOVER

The base system install failed, but ${DATASET} was already
created and still exists. Remove it before trying again:

    zfs destroy -r ${DATASET}
LEFTOVER
    fi
}
trap _on_exit EXIT

# Major and minor version of the jail, e.g. 14.4-RELEASE gives 14 and 4.
MAJOR=${VERSION%%[.-]*}
case "${VERSION}" in
    *.*) MINOR=${VERSION#*.} ; MINOR=${MINOR%%-*} ;;
    *)   MINOR=0 ;;
esac

# bsdinstall pkgbase installs the FreeBSD-set-minimal-jail package and
# its friends. Those set packages first appear in the 15.0 repositories,
# and the host only trusts the pkgbase signing key of its own major
# release, so a pkgbase install of anything older than 15 cannot work.
# Checked before anything is created.
if [ "${PKGBASE}" = "yes" ] && [ "${MAJOR}" -lt 15 ] 2>/dev/null; then
    cat >&2 <<TOO_OLD
Error: ${VERSION} cannot be installed with pkgbase (PKGBASE="yes").
pkgbase jails need FreeBSD 15.0 or later: older base repositories have
no FreeBSD-set-* packages for bsdinstall to install.

Create this jail from release tarballs instead:

    mkjail create -B -j ${JAILNAME} -a ${ARCH} -v ${VERSION}

That jail is updated with freebsd-update, so use -B with mkjail update
and mkjail upgrade on it too.
TOO_OLD
    exit 1
fi

# Work out which base repository has the requested version, and write a
# repository file for it. bsdinstall has its own repository file, but
# that one always points at the minor release of the host: on a 15.1 host
# it would install 15.1 whatever version was asked for.
# Nothing has been created yet, so a version with no repository stops here.
_pkgbase_repo() {
    # XXX the ABI and OSVERSION code is duplicated in upgrade.sh
    #
    # ARCH is the name the release tarballs use, which is uname -m. The
    # package repositories use uname -p. These differ on some platforms:
    # arm64 and aarch64, for example.
    PKGARCH="${ARCH}"
    if [ "${ARCH}" = "$(uname -m)" ]; then
        PKGARCH=$(uname -p)
    elif [ "${ARCH}" = "arm64" ]; then
        PKGARCH="aarch64"
    fi
    : ${ABI:="FreeBSD:${MAJOR}:${PKGARCH}"}
    : ${OSVERSION:="$(( MAJOR * 100000 + MINOR * 1000 ))"}

    WORKDIR=$(mktemp -d -t mkjail)

    # Use the caller's own repository files, if there are any.
    if [ -n "${BSDINSTALL_PKG_REPOS_DIR}" ]; then
        return
    fi

    # The same names as usr.sbin/bsdinstall/Makefile in the FreeBSD source.
    KEYS="pkgbase-${MAJOR}"
    case "${VERSION}" in
        *-CURRENT|*-STABLE)
            REPO="base_latest"
            KEYS="pkg"
            ;;
        *-BETA[0-9]*|*-RC[0-9]*)
            REPO="base_release_${MINOR}_$(echo "${VERSION##*-}" | tr '[:upper:]' '[:lower:]')"
            ;;
        *)
            REPO="base_release_${MINOR}"
            ;;
    esac

    if [ ! -d "/usr/share/keys/${KEYS}" ]; then
        echo "Error: this host has no signing keys for ${VERSION}: /usr/share/keys/${KEYS} does not exist." >&2
        exit 1
    fi

    if ! fetch -q -o /dev/null "https://pkg.FreeBSD.org/${ABI}/${REPO}/meta.conf"; then
        echo "Error: cannot reach the base repository for ${VERSION}:" >&2
        echo "    https://pkg.FreeBSD.org/${ABI}/${REPO}" >&2
        echo "Check that this version exists. Nothing was created." >&2
        exit 1
    fi

    BSDINSTALL_PKG_REPOS_DIR="${WORKDIR}/repos"
    mkdir "${BSDINSTALL_PKG_REPOS_DIR}"
    cat > "${BSDINSTALL_PKG_REPOS_DIR}/FreeBSD-base.conf" <<REPOCONF
FreeBSD-base: {
  url: "pkg+https://pkg.FreeBSD.org/${ABI}/${REPO}",
  mirror_type: "srv",
  signature_type: "fingerprints",
  fingerprints: "/usr/share/keys/${KEYS}",
  enabled: yes
}
REPOCONF
}

if [ "${PKGBASE}" = "yes" ]; then
    _pkgbase_repo
fi

_build() {
# Make sure the release exists for non-pkgbase installs
if [ ${PKGBASE} != "yes" ] && [ ! -d /var/db/mkjail/releases/${ARCH}/${VERSION} ]; then
    echo "Release ${VERSION} does not exist. Attempting to fetch..."
    ${SCRIPTPREFIX}/getrelease.sh FAKEARG -s "${SETS}" -v ${VERSION}
fi

# Make sure target flavor exists
if [ x"${fflag}" = x1 ] && [ ! -d /var/db/mkjail/flavours/${FLAVOUR} ]; then
    echo "Error: flavour ${FLAVOUR} does not exist. Please create it first."
    exit 1
fi

# Create the ZFS filesystem
echo "Creating ${DATASET}..."
zfs create "${DATASET}"
created=1
zfs set mkjail:version="${VERSION}" "${DATASET}"

if [ "${PKGBASE}" = "yes" ]; then
    BSDINSTALL_CHROOT="${JAILROOT}/${JAILNAME}"
    BSDINSTALL_LOG="${WORKDIR}/bsdinstall_log"
    export ABI OSVERSION BSDINSTALL_CHROOT BSDINSTALL_LOG BSDINSTALL_PKG_REPOS_DIR

    # pkg looks for the signing keys inside the jail. bsdinstall copies
    # them there only when it uses its own repository file.
    mkdir -p "${BSDINSTALL_CHROOT}/usr/share/keys"
    cp -R /usr/share/keys/* "${BSDINSTALL_CHROOT}/usr/share/keys/"

    # With --non-interactive, bsdinstall takes the package sets to install
    # from COMPONENTS. If that is not set, it installs the set for a full
    # host (FreeBSD-set-base) and the kernel debug symbols, even with
    # --jail. Ask for the jail set, FreeBSD-set-base-jail, instead.
    : ${COMPONENTS:="base-jail"}
    export COMPONENTS

    # bsdinstall sends its errors, and those of pkg, to its log instead
    # of the screen. When it fails, the log is the only place the reason
    # (repository, signature, missing package) shows up.
    if ! (yes no | bsdinstall pkgbase --jail --non-interactive); then
        echo "" >&2
        echo "Error: bsdinstall pkgbase failed for ${VERSION} (${ABI}). Its error log:" >&2
        echo "" >&2
        grep -v '^DEBUG: ' "${BSDINSTALL_LOG}" >&2 || echo "(empty)" >&2
        exit 1
    fi
else
    # Extract the files
    for set in $(echo "${SETS}"); do
        echo "Extracting ${set} into ${JAILROOT}/${JAILNAME}..."
        tar -xf /var/db/mkjail/releases/${ARCH}/${VERSION}/$set.txz -C ${JAILROOT}/${JAILNAME} ;
    done

fi
installed=1

# Always use default flavor if it exists
if [ -d /var/db/mkjail/flavours/default ] ; then
    echo "Copying in default flavor..."
    cp -a /var/db/mkjail/flavours/default/ ${JAILROOT}/${JAILNAME}
fi

if [ x"${fflag}" = x1 ] && [ "${FLAVOUR}" != "default" ]; then
    # copy in additional flavor dirs and files
    echo "Copying in ${FLAVOUR} flavor..."
    cp -a /var/db/mkjail/flavours/${FLAVOUR}/ ${JAILROOT}/${JAILNAME}
fi

# jail has to be running to pkgbase upgrade it
# but it is not running yet
if [ "${PKGBASE}" != "yes" ]; then
    ${SCRIPTPREFIX}/update.sh update -j ${JAILNAME}
fi
}

_docs() {
# pkg updates a pkgbase jail from inside the jail, where it has to replace
# files with the schg flag. See check_pkgbase_jail_settings() in lib.sh
if [ "${PKGBASE}" = "yes" ]; then
    securelevel_line=""
    chflags_line="
    allow.chflags;"
    pkgbase_note="
mkjail update and upgrade need allow.chflags for a pkgbase jail. They also
need securelevel to be 0 or lower, so do not set it higher for this jail.
"
else
    securelevel_line="
securelevel = 2;"
    chflags_line=""
    pkgbase_note=""
fi

# Give instructions
cat <<DOCS

Now put something like the following in /etc/jail.conf:

exec.start = "/bin/sh /etc/rc";
exec.stop = "/bin/sh /etc/rc.shutdown jail";
exec.clean;
mount.devfs;
path = ${JAILROOT}/\$name;${securelevel_line}

${JAILNAME} {
    host.hostname = "${JAILNAME}";
    ip4.addr = ${ip4guess};
    ip6.addr = ${ip6guess};${chflags_line}
    persist;
}
${pkgbase_note}
and then you can start the jail like so:

# service jail start ${JAILNAME}

DOCS
}

_init
_build
_docs
