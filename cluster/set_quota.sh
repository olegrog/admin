#!/bin/bash
set -eo pipefail

print_help() {
    cat << EOF
Set user quotas in their home directory.

Usage: ./$(basename "$0") [<options>]
Options:
  --soft=<size>           Set a soft user limit
  --hard=<size>           Set a hard user limit
  --group=<group>         Set a quota for all users that belong to this group
  --user=<user>           Set a quota for the specified user only
  --dump                  Show current quotas
  --yes                   Automatic yes to prompts
  --help                  Print this help
EOF
    exit 1;
}

print_quota_report() (
    local columns='User,Used,Soft,Hard,Warn,Grace,Inodes'
    columns+=',Inode soft,Inode hard,Inode warn,Inode grace'
    printf 'User quotas on %s\n' "$dir"
    xfs_quota -x -c 'report -ubih -N' "$dir" |
        gawk -v FPAT='[[][^]]*[]]|[^[:space:]]+' -v OFS='\t' 'NF { $1 = $1; print }' |
        sort -s -t $'\t' -k2,2hr |
        column -t -s $'\t' -N "$columns" -R 2,3,4,5,7,8,9,10
)

# shellcheck source=./common.sh
source "$(dirname "$0")/common.sh"

# Default values
soft=200G
hard=400G
group="$GROUP"
dir=/home

_is_master || _err "Run from the master host"
[[ $EUID -eq 0 ]] || _err "Run with sudo"

for arg; do case $arg in
    -s=*|--soft=*)      soft="${arg#*=}";;
    -h=*|--hard=*)      hard="${arg#*=}";;
    -g=*|--group=*)     group="${arg#*=}";;
    -u=*|--user=*)      user="${arg#*=}";;
    -d|--dump)          print_quota_report; exit;;
    -y|--yes)           _assume_yes=1;;
    -h|--help)          print_help;;
    -*)                 echo "Unknown option '$arg'."; print_help;;
    *)                  echo "Unknown argument '$arg'."; print_help;;
esac; done

if [[ "$user" ]]; then
    users="$user"
    unset group
else
    user="all users in group $group"
    users=$(_get_users)
fi

# Keep interpreting unsuffixed limits as KiB.
[[ $soft =~ ^[0-9]+$ ]] && soft+=K
[[ $hard =~ ^[0-9]+$ ]] && hard+=K
soft_bytes=$(numfmt --from=iec "$soft")
hard_bytes=$(numfmt --from=iec "$hard")
[[ $soft_bytes -le $hard_bytes ]] || _err "The soft limit cannot exceed the hard limit"

_ask_user "set quota $soft/$hard for $user?" || exit

_install xfsprogs
for user in $users; do
    if groups "$user" | grep -w "$group" > /dev/null; then
        uid=$(id -u -- "$user")
        xfs_quota -x -c "limit -u bsoft=$soft_bytes bhard=$hard_bytes isoft=0 ihard=0 $uid" "$dir"
        _log "Quota for $GREEN$user$NC is changed"
    fi
done
print_quota_report
