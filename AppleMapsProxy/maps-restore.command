#!/bin/zsh
set -eu
cd "${0:A:h}"
/usr/bin/python3 cache_lab.py restore
/usr/bin/open -a Maps
print 'Maps reopened with the original configuration. Backups remain in this project'"'"'s .state directory.'
