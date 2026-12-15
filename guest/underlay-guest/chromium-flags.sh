# Underlay's Chromium flags (as Arch's launcher reads them from
# /etc/chromium-flags.conf; a copy here for every distribution) added to
# CHROMIUM_FLAGS, which Debian's launcher
# and Fedora's pass to Chromium. Sourced by Debian's launcher from
# /etc/chromium.d, and by login shells from /etc/profile.d; sessions a
# display manager starts get the same from /etc/environment.d. A flag
# already there is not added twice.
if [ -r /usr/share/underlay/chromium-flags.conf ]; then
    while read -r _flag; do
        case $_flag in
            ''|\#*) ;;
            *) case " ${CHROMIUM_FLAGS:-} " in *" $_flag "*) ;; *) CHROMIUM_FLAGS="${CHROMIUM_FLAGS:+$CHROMIUM_FLAGS }$_flag" ;; esac ;;
        esac
    done < /usr/share/underlay/chromium-flags.conf
    unset _flag
    export CHROMIUM_FLAGS
fi
