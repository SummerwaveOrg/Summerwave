#!/usr/bin/env zsh

set -u

case $SUMMERWAVE_TEST_ROOT in
  /tmp/**)
    break
  ;;
  "")
    echo "Fatal: SUMMERWAVE_TEST_ROOT is not set!"
    exit 1
  ;;
    *)
    echo "Warning: Illigal SUMMERWAVE_TEST_ROOT: $SUMMERWAVE_TEST_ROOT"
    exit 1
  ;;
esac


rm -rf "$SUMMERWAVE_TEST_ROOT" || { echo "Warning: failed to clean up $SUMMERWAVE_TEST_ROOT" ; exit 1 ; }
