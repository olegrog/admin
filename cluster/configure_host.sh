#!/bin/bash
set -eo pipefail

# shellcheck source=./common.sh
source "$(dirname "$0")/common.sh"

print_help() {
    cat << EOF
Usage: ./$(basename "$0") [<options>]
Options:
  -r, --reinstall         Restore config files and update pip/proprietary packages
  -h, --help              Print this help
EOF
    exit 1
}

for arg; do case $arg in
    -r|--reinstall)     _reinstall=1;;
    -h|--help)          print_help;;
    *)                  echo "Unknown option '$arg'."; print_help;;
esac; done

[[ "$HOME" == /root ]] || _err "Run with sudo -H"

configure_swap() {
    _topic "Configure swap"
    local swapfile=/swapfile
    local swap_changed
    local file type size
    read -r file type size <<< "$(swapon --show --raw --noheadings | awk '{ print $1, $2, $3; }')"
    if [[ -n $type && $type != file ]]; then
        _warn "Swap space is not stored in a file"
        swapon --show
        return
    fi
    if [[ -n $size && $size != "$SWAP_SIZE" ]]; then
        _log "Deactivate swap since its size $size is not equal to $SWAP_SIZE"
        swapoff "$file"
        rm "$file"
        _remove_line /etc/fstab "$file"
        unset file size
    fi
    if [[ -n $file && $file != "$swapfile" ]]; then
        _log "Rename the swap file $BLUE$file$WHITE to $BLUE$swapfile$WHITE"
        swapoff "$file"
        mv "$file" "$swapfile"
        swapon "$swapfile"
        sed -i "s:$file:$swapfile:" /etc/fstab
        swap_changed=1
    fi
    if [[ -z "$size" ]]; then
        _log "Initialize $BLUE$swapfile$WHITE"
        [[ -f "$swapfile" ]] && _log "Rewrite an existing unused swap file"
        fallocate -l $SWAP_SIZE "$swapfile"
        chmod 600 "$swapfile"
        mkswap "$swapfile"
        swapon "$swapfile"
        _append /etc/fstab "$swapfile\tnone\tswap\tsw\t0\t0"
        swap_changed=1
    fi
    if [[ $swap_changed ]]; then
        if swapon --show | tee /dev/stderr | grep . > /dev/null; then
            _log "Swap is activated successfully"
        else
            _err "Swap is not activated"
        fi
    fi
    _set_sysctl_option 99-swappiness.conf vm.swappiness 10 \
        "Do not use swap until RAM is 90% full"
}

configure_ssh() {
    _topic "Configure SSH"
    _install openssh-server
    local pa="PasswordAuthentication"
    if ! grep -q "^$pa no" /etc/ssh/sshd_config; then
        _log "Forbid SSH authentication by password"
        sed -i "s/#$pa yes/$pa no/" /etc/ssh/sshd_config
        systemctl reload ssh
    fi
}

configure_ldap() {
    _topic "Configure LDAP client for NSS"
    unset _is_modified
    _log "Set ${CYAN}DebConf$WHITE selections"
    cat <<EOF | debconf-set-selections
nslcd	        nslcd/ldap-base	string  $LDAP_BASE
nslcd	        nslcd/ldap-uris	string	ldap://$SERVER
libnss-ldapd    libnss-ldapd/nsswitch   multiselect passwd, group, shadow, hosts
EOF
    _install libnss-ldapd
    if ! grep -q "hosts: *files *ldap" /etc/nsswitch.conf; then
        _log "Set LDAP priority higher than DNS for host NSS"
        sed -i 's/^hosts:\( *\)files \(.*\) ldap$/hosts:\1files ldap \2/' /etc/nsswitch.conf
        _is_modified=1
    fi
    _install libpam-ldapd
    _purge libpam-sss "use LDAP authentication directly"
    if grep -q "use_authtok" /etc/pam.d/common-*; then
        _log "Update ${CYAN}PAM$WHITE rules"
        # Prevent UNIX authentication when password is changing
        sed -i 's/use_authtok //g' /etc/pam.d/common-password
        # Update PAM automatically to ensure correctness of /etc/pam.d/* files
        DEBIAN_FRONTEND=noninteractive pam-auth-update
        _is_modified=1
    fi
    # GDM greeter UID lookup failure (Ubuntu 26.04): https://bugs.launchpad.net/bugs/2172198
    local passwd_cache='^([[:blank:]]*enable-cache[[:blank:]]+passwd[[:blank:]]+)yes\b'
    if [[ -f /etc/nscd.conf ]] && grep -Eq "$passwd_cache" /etc/nscd.conf; then
        _log "Disable the ${CYAN}nscd$WHITE passwd cache"
        sed -i -E "s/$passwd_cache/\1no/" /etc/nscd.conf
        _is_modified=1
    fi
    [[ -z "$(_get_hosts)" ]] && _err "LDAP databases are not included in NSS lookups"
    [[ $_is_modified ]] && _restart_daemon nscd
    if [[ $(awk -F: '$3 >= 1000' /etc/passwd | wc -l) -eq 1 ]]; then
        # To prevent gnome-initial-setup after reboot
        _log "Add a dummy UNIX user $GREEN$(hostname)$WHITE"
        useradd -M "$(hostname)"
    fi
}

configure_autofs() {
    _topic "Configure autofs over NFS"
    local nfs_mounts=(opt home)

    # A leftover package-installation bind mount hides the NFS mounts under /opt.
    while [[ /opt -ef /mnt/opt ]] && mountpoint -q /opt; do
        _log "Unmount the temporary bind mount over $BLUE/opt$WHITE"
        umount /opt || _err "Failed to unmount the temporary bind mount over $BLUE/opt$RED"
    done
    _install nfs-common autofs
    for dir in "${nfs_mounts[@]}"; do
        _append /etc/auto.master "$(printf '%-8s%s\n' "/$dir" "/etc/auto.$dir --timeout=100000")"
        _append "/etc/auto.$dir" "$(printf '%-4s%s\n' "*" "$SERVER:/$dir/&")"
    done
    if [[ $(find /home -maxdepth 1 | wc -l) -gt 1 ]]; then
        if ! mount | grep -F "on /home " > /dev/null; then
            _log "Move $BLUE/home/*$WHITE to $BLUE/home_/$WHITE"
            mkdir -p /home_
            mv /home/* /home_
        fi
    fi
    systemctl reload autofs
    for dir in "${nfs_mounts[@]}"; do
        _log "Wait until $BLUE/$dir$WHITE is mounted"
        until mount | grep -F "/etc/auto.$dir" > /dev/null; do sleep 0.1; done
    done

    # If snapd started earlier than autofs, then snap applications failed to use the home directory
    # https://forum.snapcraft.io/t/cannot-open-path-of-the-current-working-directory-permission-denied-bis/28704/61
    _append /lib/systemd/system/snapd.service.d/snapd-after-autofs.conf \
        "[Unit]" "After=snapd.socket autofs.service"
}

configure_admins() {
    _topic "Configure admin permissions"
    local admin_key
    if ! groups $ADMIN | grep sudo > /dev/null; then
        _log "Add $GREEN$ADMIN$WHITE to sudoers"
        usermod -a -G sudo "$ADMIN"
    fi
    mkdir -p /root/.ssh
    chmod 700 /root/.ssh
    admin_key=$(cat "$(_get_home $ADMIN)/.ssh/id_rsa.pub")
    _append /root/.ssh/authorized_keys "$admin_key"
    chmod 600 /root/.ssh/authorized_keys
    _append /root/.forward "$ADMIN@$DOMAIN_NAME"
}

configure_local_home() {
    _topic "Set up $BLUE$LOCAL_HOME$YELLOW"
    local root_device
    get_device() {
        basename "$(mount | grep " $1 " | cut -f1 -d' ' | sed 's/[0-9]*//g')"
    }
    [[ -d "$LOCAL_HOME" ]] || { _warn "Directory $BLUE$LOCAL_HOME$RED does not exists"; return; }
    root_device=$(get_device '/');
    if [[ -d "/sys/block/$root_device" \
        && "$(cat /sys/block/"$root_device"/queue/rotational)" -eq 0 ]]; then
        _log "System is installed on the SSD drive"
        grep -v '^#' /etc/fstab | grep -F "$LOCAL_HOME" > /dev/null \
            || _err "There is no $BLUE$LOCAL_HOME$WHITE in $BLUE/etc/fstab$WHITE"
    fi
    for user in $(_get_users); do
        [[ "$(id -gn "$user")" == "$GROUP" ]] || continue
        if ! [[ -d "$LOCAL_HOME/$user" ]]; then
            _log "Create $BLUE$LOCAL_HOME/$user$WHITE"
            mkdir -p "$LOCAL_HOME/$user"
        fi
        chown "$user:$GROUP" "$LOCAL_HOME/$user"
    done
}

configure_apt() {
    _topic "Configure APT"
    local uu='Unattended-Upgrade'
    local file='/etc/apt/apt.conf.d/20auto-upgrades'
    if grep -q "$uu \"1\"" $file; then
        sed -i "s/$uu \"1\"/$uu \"0\"/" "$file"
        _log "Auto-upgrade is turned off"
    fi
}

configure_memory_management() {
    _topic "Configure memory management"
    # NB: In-kernel OOM does not work in practice => we rely on earlyoom
    _install earlyoom
    # 1. Force OOM killer to do its work without investigation
    # https://remoteshaman.com/unix/common/overcommitting-linux-memory-and-admin-reserve-kbytes
    _set_sysctl_option 60-oom.conf vm.oom_kill_allocating_task 1 \
        "Enable killing the OOM-triggering task in out-of-memory situations"
    # 2. Set memory limits for users
    _append /etc/systemd/system/user-.slice.d/50-memory.conf \
        "[Slice]" \
        "MemoryHigh=$1" \
        "MemoryMax=$2"
    [[ ! $_modified ]] || systemctl daemon-reload
}

configure_environment_modules() {
    _topic "Configure Environment Modules"
    # Use Lmod instead of Environment Modules
    #_install environment-modules
    #_append /etc/environment-modules/modulespath /opt/modules
    #_append /etc/bash.bashrc ". /etc/profile.d/modules.sh"
    _install lmod
    _append /etc/lmod/modulespath /opt/modules
    _append /etc/bash.bashrc ". /etc/profile.d/lmod.sh"
}

configure_shell() {
    _topic "Configure shell"
    # `bash` is chosen instead of faster `dash` only for Ansys
    # See https://wiki.ubuntu.com/DashAsBinSh for details
    if [[ $(ls -la /bin/sh) == *dash* ]]; then
        _log "Set ${MAGENTA}bash$WHITE as the default system shell"
        debconf-set-selections <<< "dash dash/sh boolean false"
        DEBIAN_FRONTEND=noninteractive dpkg-reconfigure dash
    fi
}

configure_hpc() {
    _topic "Configure MPI"
    if [[ $(cat /proc/sys/kernel/yama/ptrace_scope) == 1 ]]; then
        _set_sysctl_option 10-ptrace.conf kernel.yama.ptrace_scope 0 \
            "Allow ptracing of non-child processes by non-root users"
    fi
    _topic "Configure performance counters"
    if [[ $(cat /proc/sys/kernel/perf_event_paranoid) -gt 1 ]]; then
        _set_sysctl_option 99-perf.conf kernel.perf_event_paranoid 1 \
            "Allow running perf by non-root users"
    fi
}

configure_slurm() {
    _topic "Configure Slurm"
    _install --collection="Slurm" slurmd slurm-client slurm-wlm-torque
    _copy /etc/munge/munge.key
    [[ $_modified ]] && _restart_daemon munge
    _symlink /etc/slurm/slurm.conf
    [[ $_modified ]] && { sleep 1; _restart_daemon slurmd; }
    _symlink /etc/slurm/task_prolog.sh
    _symlink /etc/slurm/cgroup.conf
    _postpone_daemon_after_mount slurmd $CONFIG
    # TODO(olegrog): we have to resume host manually
    _add_cron "@reboot sleep 100 && /usr/bin/scontrol update nodename=$(hostname) state=idle"
}

install_nvidia_drivers() {
    _topic "Install drivers"
    local package version best_version running_version
    local -a installed_packages=()

    running_version=$(cat /sys/module/nvidia/version 2>/dev/null) || running_version=

    # Real driver packages depend on kernel components. Transitional packages do not.
    while read -r package version; do
        installed_packages+=("$package")
        version=${version#*:}
        if [[ ${version%%-*} == "$running_version" ]]; then
            _log "Loaded NVIDIA driver $running_version ($package)"
        fi
    done < <(dpkg-query -W -f='${db:Status-Abbrev}\t${Package}\t${Version}\t${Depends}\n' \
        'nvidia-driver-*' 2>/dev/null |
        awk -F '\t' '$1 ~ /^ii/ && $4 ~ /nvidia-kernel-common-/ { print $2, $3 }')

    best_version="$(apt-cache search nvidia-driver \
        | grep -oE "nvidia-driver-[0-9]{3}" | sort -V | tail -1)"

    if [[ ${#installed_packages[@]} -eq 0 ]]; then
        _install "$best_version"
    elif [[ " ${installed_packages[*]} " != *" $best_version "* &&
            " ${installed_packages[*]} " != *" $best_version-"* ]]; then
        _warn "Available package $MAGENTA$best_version$RED is newer"
    fi
    compgen -G '/proc/driver/nvidia/gpus/*/information' > /dev/null \
        || _warn "NVIDIA driver is not used. Try to reboot"
}

install_nvidia_container_toolkit() (
    local repo=https://nvidia.github.io/libnvidia-container
    local key=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
    local sources=/etc/apt/sources.list.d/nvidia-container-toolkit.list
    local tmp key_added

    if [[ ! -s $key ]]; then
        _install gpg
        tmp=$(mktemp "$key.XXXXXX")
        trap 'rm -f "$tmp"' EXIT
        curl -fsSL --retry 2 --max-time 20 "$repo/gpgkey" | gpg --dearmor > "$tmp" ||
            _err "Failed to fetch the NVIDIA Container Toolkit APT signing key"
        chmod 0644 "$tmp"
        mv "$tmp" "$key"
        key_added=1
    fi

    _append "$sources" "deb [signed-by=$key] $repo/stable/deb/\$(ARCH) /"
    if [[ $_modified || $key_added ]] ||
        ! apt-cache show nvidia-container-toolkit > /dev/null 2>&1; then
        apt-get update
    fi

    _install nvidia-container-toolkit
)

configure_zabbix_server() {
    _topic "Configure Zabbix server"
    _install --collection=Zabbix \
        mysql-server zabbix-server-mysql zabbix-frontend-php \
        apache2 libapache2-mod-php php-mysql openssl
    systemctl enable --now mysql

    local credentials=/etc/zabbix/zabbix_server.conf.d/cluster.conf
    local frontend=/etc/zabbix/zabbix.conf.php
    local password database dbversion
    local zabbix_changed= apache_changed=
    if [[ -f $credentials ]]; then
        password=$(sed -n 's/^DBPassword=//p' "$credentials")
        [[ $password ]] || _err "DBPassword is missing in $credentials"
    else
        database=$(mysql -NBe "SHOW DATABASES LIKE 'zabbix'") \
            || _err "Cannot connect to the local MySQL server"
        [[ ! $database ]] || _err "Configure the existing Zabbix credentials in $credentials"
        password=$(openssl rand -hex 24)
        (umask 027; printf 'DBPassword=%s\n' "$password" > "$credentials")
        chown root:zabbix "$credentials"
        zabbix_changed=1
    fi
    mysql <<EOF
CREATE DATABASE IF NOT EXISTS zabbix CHARACTER SET utf8mb4 COLLATE utf8mb4_bin;
CREATE USER IF NOT EXISTS 'zabbix'@'localhost' IDENTIFIED BY '$password';
GRANT ALL ON zabbix.* TO 'zabbix'@'localhost';
EOF
    dbversion=$(mysql -NBe "SHOW TABLES LIKE 'dbversion'" zabbix) \
        || _err "Cannot check the Zabbix database schema"
    if [[ ! $dbversion ]]; then
        _log "Initialize the Zabbix database"
        zcat /usr/share/zabbix-server-mysql/{schema,images,data}.sql.gz | mysql zabbix
        zabbix_changed=1
    fi
    if [[ ! -f $frontend ]]; then
        (umask 027
         sed "s/\['PASSWORD'\].*= '';/['PASSWORD'] = '$password';/" \
             /usr/share/zabbix/conf/zabbix.conf.php.example > "$frontend")
        chown root:www-data "$frontend"
        apache_changed=1
    fi
    # The Ubuntu package still names PHP 8.2 here; use the loaded PHP module.
    local apache_conf=/etc/apache2/conf-available/zabbix-frontend-php.conf
    local php_module='<IfModule mod_php[0-9.]*\.c>'
    if grep -q "$php_module" "$apache_conf"; then
        sed -i "s/$php_module/<IfModule php_module>/" "$apache_conf"
        apache_changed=1
    fi
    # Backport ZBX-27513: PHP 8.5 deprecates null array keys (fixed in Zabbix 7.0.31).
    #shellcheck disable=SC2016
    local widget_check='!array_key_exists($widget_last_type, $known_widgets)'
    local dashboard=/usr/share/zabbix/include/classes/helpers/CDashboardHelper.php
    if grep -Fq "if ($widget_check)" "$dashboard"; then
        sed -i "s/if ($widget_check)/if (\$widget_last_type === null || $widget_check)/" \
            "$dashboard"
        apache_changed=1
    fi
    # Top hosts columns can omit their optional base color.
    local top_hosts=/usr/share/zabbix/widgets/tophosts/views/widget.view.php
    local base_color="\$column_config['base_color']"
    if grep -Fq "\$color = $base_color;" "$top_hosts" &&
        ! grep -Fq "$base_color ??= '';" "$top_hosts"; then
        sed -i "/[$]color = .*base_color.*;/s/^[[:blank:]]*/&$base_color ??= '';\n&/" "$top_hosts"
        apache_changed=1
    fi
    # Apache denies executable memory, which prevents PCRE JIT from running.
    _append /etc/apache2/conf-available/zabbix-cluster.conf \
        "ServerName $(hostname -s).$DOMAIN_NAME" \
        "<Directory /usr/share/zabbix>" \
        "    php_flag pcre.jit Off" \
        "</Directory>"
    if [[ $_modified || ! -e /etc/apache2/conf-enabled/zabbix-frontend-php.conf ||
        ! -e /etc/apache2/conf-enabled/zabbix-cluster.conf ]]; then
        a2enconf zabbix-frontend-php zabbix-cluster
        apache_changed=1
    fi
    if [[ $apache_changed ]]; then
        apache2ctl configtest
    fi
    systemctl enable --now zabbix-server apache2
    if [[ $zabbix_changed ]]; then
        _restart_daemon zabbix-server
    fi
    if [[ $apache_changed ]]; then
        systemctl reload apache2
    fi
    _log "Zabbix dashboard: http://$SERVER/zabbix/"
}

configure_zabbix() {
    _topic "Configure Zabbix monitoring"
    _install zabbix-agent2
    if _is_master; then
        configure_zabbix_server
    fi

    local conf=/etc/zabbix/zabbix_agent2.d/cluster.conf
    _append "$conf" \
        "Server=127.0.0.1,::1,$SERVER" \
        "ServerActive=$SERVER" \
        "Hostname=$(hostname -s)" \
        "HostMetadata=CMT-cluster"

    zabbix_agent2 -T -c /etc/zabbix/zabbix_agent2.conf
    if [[ $_modified ]]; then
        _restart_daemon zabbix-agent2
    fi
    systemctl enable --now zabbix-agent2
}

install_software() {
    _topic "Install software"
    local kernel_version
    kernel_version=$(dpkg-query --list "linux-image-*" | grep "^ii" | \
        grep -oE "[0-9][0-9\.-]+-generic"  | sort -V | tail -1)

    _install --collection=Auxiliary \
        ack ripgrep vim ranger tcl kdiff3 meld locate tmux at pv source-highlight mc jq
    _install --collection=Repository \
        aptitude software-properties-common snapd
    _install --collection="from Snap" --snap \
        chromium telegram-desktop vlc shellcheck julia codium firefox aws-cli nvim sublime-text tldr
    _refresh_snap julia edge
    _install --collection="Remote desktop" \
        ubuntu-gnome-desktop xrdp tigervnc-standalone-server xfce4-session
    _add_user_to_group xrdp ssl-cert
    # Preconfigure postfix used by mail
    debconf-set-selections <<< "postfix postfix/main_mailer_type string 'Internet Site'"
    debconf-set-selections <<< "postfix postfix/mailname string $(hostname).$DOMAIN_NAME"
    _install --collection=Diagnostic \
        htop pdsh clustershell clusterssh ncdu nmap mesa-utils mailutils net-tools gpustat \
        lastlog2 powertop lm-sensors glances sysstat acct linux-tools-"$kernel_version" \
        fio nvtop cpu-x stress-ng
    # Configure pdsh and clush using the same host list.
    _append /etc/environment "PDSH_RCMD_TYPE=ssh" "WCOLL=$CONFIG/hosts"
    _append /etc/clustershell/groups.conf.d/cluster.conf '[cluster]' \
        "map: test \"\$GROUP\" = all && cat $CONFIG/hosts" "all: cat $CONFIG/hosts" 'list: echo all'
    if grep -qx 'default: local' /etc/clustershell/groups.conf; then
        sed -i 's/^default: local$/default: cluster/' /etc/clustershell/groups.conf
    fi
    # Enable sysstat data collection
    _append /etc/default/sysstat 'ENABLED="true"'
    [[ $_modified ]] && _restart_daemon sysstat
    _install --collection=Compilers \
        g++ gfortran clang clang-tidy clang-format clang-tools cabal-install cppcheck \
        libc++-dev libc++abi-dev lldb llvm
    _install --collection=Development \
        valgrind git git-lfs subversion cmake flex build-essential doxygen pax-utils ninja-build \
        gcovr bazel-bootstrap mercurial elfutils
    _install --collection=Multimedia \
        ffmpeg imagemagick smpeg-plaympeg vulkan-tools
    _install --collection=Visualization \
        gnuplot graphviz
    _install --collection="Scientific tools" \
        gmsh hdf5-tools openbabel
    _install --collection="Development libraries" \
        libboost-all-dev libblas-dev liblapack-dev zlib1g-dev trilinos-all-dev libasio-dev \
        libpng-dev libvtk9-dev libgoogle-perftools-dev libotf2-trace-dev
    _install --collection=Octave \
        octave octave-bim octave-data-smoothing octave-divand octave-doc octave-fpl octave-general \
        octave-geometry octave-interval octave-io octave-level-set octave-linear-algebra \
        octave-miscellaneous octave-msh octave-nlopt octave-nurbs octave-optiminterp \
        octave-parallel octave-splines octave-strings octave-struct octave-tsa
    _install --collection=Python \
        python3 python3-pip jupyter python-is-python3 pipx pylint \
        python3-numpy python3-scipy python3-sympy python3-matplotlib python3-mpi4py
    _install --collection="Python libraries" --pip \
        scikit-learn numba flake8 yapf nvidia-ml-py
    if _has_gpu; then
        debconf-set-selections <<< "nvidia-cudnn nvidia-cudnn/question select I Agree"
        debconf-set-selections <<< "nvidia-cudnn nvidia-cudnn/license note"
        _install --collection="CUDA libraries" \
            nvidia-cuda-toolkit nvidia-cuda-gdb nvidia-cudnn
        # Permit profiling for all users
        _append /etc/modprobe.d/cuda.conf 'options nvidia "NVreg_RestrictProfilingToAdminUsers=0"'
        if [[ $_modified ]]; then
            update-initramfs -u
            _log "Reboot is needed"
        fi
        _install --collection="PyTorch" --pip torch torchvision torchaudio
        if [[ $_installed_now ]]; then
            if [[ $(python -c "import torch; print(torch.cuda.is_available())") != 'True' ]]; then
                _warn "CUDA is not available for ${MAGENTA}PyTorch$NC"
            fi
        fi
        _install --collection="Python for GPGPU" --pip \
            keras tensorflow opencv-python
    fi
    _install --collection=MPI \
        openmpi-common openmpi-bin libopenmpi-dev
    _install --collection=LaTeX \
        texlive-latex-extra biber texlive-xetex texlive-luatex cm-super texlive-science dvipng \
        texlive-extra-utils
    _install --collection="for Basilisk" \
        gifsicle pstoedit swig libpython3-dev libosmesa6-dev libglew-dev
    _install --collection="for OpenFOAM" \
        libreadline-dev libncurses-dev libgmp-dev libmpfr-dev libmpc-dev
    _install --collection="for Firedrake" \
        bison python3-tk python3-venv libopenblas-dev
    _install --collection="for ANSYS" \
        csh xfonts-75dpi xfonts-100dpi libjpeg62
    if [[ $_installed_now ]]; then
        _restart_daemon gdm
    fi
    _install --collection="for VASP" \
        libfftw3-dev libhdf5-openmpi-dev libscalapack-openmpi-dev
    _install --collection="for Siesta" libnetcdff-dev
    java_version=$(java --version | sed -n '1p' | cut -d' ' -f2 | cut -d. -f1)
    _install --collection="for Abaqus" \
        csh openjdk-"$java_version"-jre libxm4 mksh
}

# This function is currently not used, but contains details of master host configuration
install_software_on_master_host() {
    ### SLURM ###
    _install slurmctld

    mkdir -p $CONFIG/etc/munge
    cp /etc/munge/munge.key $CONFIG/etc/munge/
    chown -R munge:munge $CONFIG/etc/munge
    chmod -R og-rx $CONFIG/etc/munge

    mkdir -p $CONFIG/etc/slurm
    mv /etc/slurm/slurm.conf $CONFIG/etc/slurm
    # Run with `-i` after incompatible upgrade: slurmctld -i

    ### Software RAID ###
    local device=/dev/md0 fstype
    _install mdadm

    # Assemble a pre-existing array
    mdadm -A --auto=md "$device"
    # To change config only:
    #_append /etc/mdadm/mdadm.conf "$(mdadm --detail --scan)"
    fstype="$(blkid -o value -s TYPE "$device")"
    _append /etc/fstab "$device\t/home\t$fstype\tdefaults,usrquota\t0\t2"

    ### LDAP ###
    # NB: backup is stores in /var/lib/ldap-account-manager/config/
    _install ldap-account-manager
    _install php7.4-curl php7.4-gmp php7.4-ldap  php7.4-zip php7.4-mbstring php7.4-gd
    _install migrationtools
    if [[ $_installed_now ]]; then
        _append /etc/migrationtools/migrate_common.ph "$DEFAULT_BASE = \"$LDAP_BASE\";" \
            "$IGNORE_UID_BELOW = 1000;" "$IGNORE_GID_BELOW = 1000;"
    fi
    delgroup $GROUP || _log "There is no unix group $CYAN$GROUP$NC"

    ### Spack ###
    git clone -c feature.manyFiles=true https://github.com/spack/spack.git /opt/spack
    local spack_cron="/etc/cron.daily/spack"
    [[ -f "$spack_cron" ]] || echo "#!/bin/sh" > "$spack_cron"
    _append "$spack_cron" "cd /opt/spack" "sudo -u $ADMIN git pull -q"
    chmod +x "$spack_cron"
}

configure_anydesk_repository() (
    local key=/etc/apt/keyrings/keys.anydesk.com.asc
    local sources=/etc/apt/sources.list.d/anydesk-stable.sources
    local legacy_list=${sources%.sources}.list
    local legacy_key=/etc/apt/trusted.gpg.d/anydesk.asc
    local armor='-----BEGIN PGP PUBLIC KEY BLOCK-----'
    local tmp changed
    local -a entry=(
        'Types: deb'
        'URIs: https://deb.anydesk.com'
        'Suites: all'
        'Components: main'
        "Signed-By: $key"
    )

    if ! grep -Fxq -e "$armor" "$key" 2>/dev/null; then
        install -d -m 0755 "${key%/*}"
        tmp=$(mktemp "$key.XXXXXX")
        trap 'rm -f "$tmp"' EXIT
        curl -fsSL --retry 2 --retry-all-errors --max-time 20 \
            https://keys.anydesk.com/repos/DEB-GPG-KEY -o "$tmp" ||
            _err "Failed to download the AnyDesk APT signing key"
        grep -Fxq -e "$armor" "$tmp" || _err "Invalid AnyDesk APT signing key"
        chmod 0644 "$tmp"
        mv "$tmp" "$key"
        changed=1
    fi

    if ! cmp -s <(sed '/^#/d' "$sources" 2>/dev/null) <(printf '%s\n' "${entry[@]}"); then
        rm -f "$sources"
        _append "$sources" "${entry[@]}"
    fi
    if [[ -e $legacy_list || -e $legacy_key ]]; then
        rm -f "$legacy_list" "$legacy_key"
        changed=1
    fi
    if [[ $changed || $_modified ]]; then
        apt-get update
    fi
)

# For software installed to /opt from deb packages
install_proprietary_software() {
    _topic "Install proprietary software"

    ### Teamviewer ###
    # Old way:
    #_append /etc/apt/sources.list.d/teamviewer.list \
    #    "deb http://linux.teamviewer.com/deb stable main"
    #_install --use-opt teamviewer
    #_append /etc/apt/sources.list.d/google-chrome.list \
    #    "deb [arch=amd64] http://dl.google.com/linux/chrome/deb/ stable main"
    #if [[ $_modified ]]; then
    #    curl -s https://dl-ssl.google.com/linux/linux_signing_key.pub | apt-key add -
    #    apt-get update
    #fi
    # Alternative way (also adds google-chrome.list):
    _install --use-opt --deb-from-distrib "teamviewer_*_amd64.deb"
    _postpone_daemon_after_mount teamviewerd /opt/teamviewer

    ### Google Chrome ###
    _install --use-opt --deb-from-distrib "google-chrome-stable_*_amd64.deb"

    ### AnyDesk ###
    configure_anydesk_repository
    _install ${_reinstall:+--upgrade} anydesk
}

activate_opt_software() {
    _topic "Setup the installed software"
    _append /etc/bash.bashrc ". /opt/spack/share/spack/setup-env.sh"
    _copy /usr/share/applications/Mathematica.desktop
    _copy /usr/share/applications/Trello.desktop

    # Activate indirect GLX (needed, e.g., for Abaqus)
    # https://askubuntu.com/questions/1100451/how-to-enable-allowindirectglx-on-ubuntu-18-04-with-nvidia-1050ti
    _append /etc/X11/xorg.conf.d/10-indirectglx.conf \
        'Section "ServerFlags"' '  Option "AllowIndirectGLX" "on"' \
        '  Option "IndirectGLX" "on"' 'EndSection'
}

disable_unused_services() {
    _topic "Disable unused services"
    _disable_daemon apport
    if grep -Fq "^enabled *= *1" /etc/default/apport; then
        # Legacy way to stop apport
        _log "Ubuntu's automatic crash reporting tool is disabled"
        sed -i 's/^enabled *= *1/enabled=0/' /etc/default/apport
    fi
    if [[ -f /var/lib/apport/autoreport ]]; then
        _log "Remove current queue of crash reports"
        rm -f /var/lib/apport/autoreport
        systemctl stop apport-autoreport
        systemctl reset-failed apport-autoreport
    fi
}

fix_system_bugs() {
    _topic "Fix known unresolved system bugs"
    # Ubuntu 26.04: ssh connection to hosts failed using LDAP authentication
    # https://gitlab.com/apparmor/apparmor/-/merge_requests/2170
    if [[ -f /etc/apparmor.d/unix-chkpwd ]]; then
        _append /etc/apparmor.d/local/unix-chkpwd \
            '/att/unix-chkpwd/run/nslcd/socket rw,'
        if [[ $_modified ]]; then
            apparmor_parser -r /etc/apparmor.d/unix-chkpwd
        fi
    fi
    # https://unix.stackexchange.com/a/496519/364211
    _symlink /etc/polkit-1/localauthority/50-local.d/color.pkla
    if [[ $_modified ]]; then
        _restart_daemon polkit
    fi
    if _has_gpu; then
        # Help tensorflow to find the CUDA libraries
        # https://discuss.tensorflow.org/t/cant-find-libdevice-directory-cuda-dir-nvvm-libdevice/11896
        _append /etc/profile.d/tensorflow.sh "export XLA_FLAGS=--xla_gpu_cuda_data_dir=/usr/lib/cuda"
        _append /etc/bash.bashrc ". /etc/profile.d/tensorflow.sh"
    fi
}

if [[ -t 1 ]]; then
    # We are in the interactive mode
    if _is_master; then
        if _ask_user "reconfigure all hosts"; then
            for host in $(_get_hosts); do
                [[ "$(hostname)" == "$host" ]] && continue
                #shellcheck disable=SC2029
                ssh "$host" "$(realpath "$0")" "$@"
            done
        else
            _ask_user "configure $(hostname)" || exit
        fi
    else
        _ask_user "configure $(hostname)" || exit
    fi
fi

_block "Configure" "$(hostname)"

_install --collection="Precursory" \
    colordiff curl

if _is_master; then
    configure_memory_management '70%' '80%'
else
    configure_memory_management '90%' '95%'
fi
configure_swap
configure_ssh
configure_ldap
if ! _is_master; then
    configure_autofs
    _check_if_dir_exists "$CONFIG"
    configure_admins
    configure_local_home
fi
configure_slurm
configure_apt
configure_environment_modules
configure_shell
configure_hpc
if _has_gpu; then
    install_nvidia_drivers
    install_nvidia_container_toolkit
fi
install_software
configure_zabbix
install_proprietary_software
activate_opt_software
disable_unused_services
fix_system_bugs

_topic "Set the performance power profile"
powerprofilesctl set performance || _warn "Could not set the performance power profile"

_topic "Update database for mlocate"
updatedb

_topic "All work has been successfully completed"
