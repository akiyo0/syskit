#!/bin/zsh
set -eu
cd "${0:A:h}"
/usr/bin/python3 cache_lab.py apply CN
/usr/bin/open -a Maps
print 'Maps opened with the China configuration; it restores automatically in 5 minutes. To switch to Korea or end early, double-click the corresponding .command.'
