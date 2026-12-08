Name:           wattpulse
Version:        4.11.2
Release:        1%{?dist}
Summary:        Linux power diagnostic: voltage sag, battery wear and throttle attribution
License:        MIT
BuildArch:      noarch
Source0:        %{name}-%{version}.tar.gz
Requires:       bash
Requires:       coreutils
Requires:       gawk
Suggests:       systemd
Suggests:       upower
Suggests:       jq
Suggests:       curl
BuildRequires:  make

%description
WattPulse is a pure-bash power diagnostic for Linux laptops, single board computers, desktops
and UPS-backed machines. It separates a supply that sags under load from one that is simply low,
reports battery wear and charge behaviour, and ends with a verdict, a cause and an exit code.
This package installs the tool, its libraries, the man page, the shell completion and the
systemd units. The units are installed but not enabled.

%prep
%setup -q

%build

%install
rm -rf %{buildroot}
make install PREFIX=/usr DESTDIR=%{buildroot}
install -D -m 0644 packaging/completions/wattpulse.bash \
    %{buildroot}%{_datadir}/bash-completion/completions/wattpulse
install -d %{buildroot}%{_sysconfdir}/systemd/system
install -m 0644 packaging/systemd/*.service packaging/systemd/*.timer \
    %{buildroot}%{_sysconfdir}/systemd/system/

%files
%{_bindir}/wattpulse
%{_datadir}/wattpulse
%{_datadir}/doc/wattpulse
%{_mandir}/man1/wattpulse.1*
%{_datadir}/bash-completion/completions/wattpulse
%{_sysconfdir}/systemd/system/wattpulse.service
%{_sysconfdir}/systemd/system/wattpulse-check.service
%{_sysconfdir}/systemd/system/wattpulse-check.timer
%{_sysconfdir}/systemd/system/wattpulse-metrics.service
%{_sysconfdir}/systemd/system/node_exporter-wattpulse.service

%changelog
* Tue Dec 08 2026 Piotr Adamiak <maintainer@slonik.vip> - 4.11.2-1
- Fix the vcgencmd throttle bit mapping.

* Tue Dec 08 2026 Piotr Adamiak <maintainer@slonik.vip> - 4.11.1-1
- Package the 4.11.1 checkout.

* Fri Oct 30 2026 Piotr Adamiak <maintainer@slonik.vip> - 4.11.0-1
- Package the 4.11.0 checkout.
