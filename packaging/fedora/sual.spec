# Builds sual from source, for Fedora on x86_64 and aarch64, in COPR or with
# rpmbuild. sual needs Zig 0.17, which Fedora's own zig package may not
# match, so the build uses the official Zig 0.17.1 release as a source. The
# build then needs no network, as COPR and mock require.

%global zigver 0.17.1
# The binary is static and has no build ID, which debuginfo extraction needs.
%global debug_package %{nil}

Name:           sual
Version:        0.1.0
Release:        1%{?dist}
Summary:        Quick LLM help for terminal work, inside the terminal
License:        LicenseRef-TODO
URL:            https://github.com/Kadirhan08/sual
Source0:        %{url}/archive/refs/tags/v%{version}/%{name}-%{version}.tar.gz
Source1:        https://ziglang.org/download/%{zigver}/zig-x86_64-linux-%{zigver}.tar.xz
Source2:        https://ziglang.org/download/%{zigver}/zig-aarch64-linux-%{zigver}.tar.xz

ExclusiveArch:  x86_64 aarch64
Requires:       bash

%description
Ask a question with Ctrl+G or `sual "question"`. sual shows a short answer
and a few proposed commands. The one you pick lands on your prompt line, and
your own shell runs it. The model never runs anything itself.

%prep
%autosetup
%ifarch x86_64
tar -xJf %{SOURCE1}
%endif
%ifarch aarch64
tar -xJf %{SOURCE2}
%endif

%global zig ZIG_GLOBAL_CACHE_DIR=$PWD/zig-global-cache ./zig-%{_arch}-linux-%{zigver}/zig

%build
# An explicit target builds for the baseline CPU of the architecture.
%{zig} build -Dtarget=%{_arch}-linux -Doptimize=safe -Dstrip

%check
%{zig} build test

%install
install -Dpm 0755 zig-out/bin/sual %{buildroot}%{_bindir}/sual

%files
%doc README.md
%{_bindir}/sual

%changelog
* Tue Dec 01 2026 Kadirhan08 <Kadirhan08@users.noreply.github.com> - 0.1.0-1
- First package
