#!/bin/zsh
set -eu
cd "${0:A:h:h}"
perl -0777 -ne '
    s{//[^\n]*|/\*.*?\*/}{ }gs;
    while (/\bimport\s+(?:(?:class|struct|enum|protocol|typealias|func|let|var)\s+)?([\w.]+)/g) {
        next if $1 =~ /^(SwiftUI|AppKit|Foundation|Darwin|Metal|QuartzCore|IOSurface|XPC|Combine|Observation|Sparkle|SwiftVMProtocol|Carbon\.HIToolbox|UniformTypeIdentifiers|ServiceManagement)$/;
        die "$ARGV: import $1 is not allowed in App/\n";
    }
' App/**/*.swift
