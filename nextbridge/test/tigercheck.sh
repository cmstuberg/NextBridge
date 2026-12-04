#!/bin/sh
# Fails the build on calls that exist only from 10.5 on and that the 10.4 SDK
# can't catch because the receiver is an id: -longLongValue, -boolValue and
# -integerValue sent to a field of the engine's text replies (an NSString).
# On Tiger these throw and the whole reply is lost. Use NBLongLong() (NBUI.h).
cd "$(dirname "$0")/.." || exit 1
bad=$(grep -nE 'objectAtIndex:[^]]*\] *(longLongValue|boolValue|integerValue|unsignedIntegerValue)\]|(integerValue|unsignedIntegerValue)\]' app/*.m engine/*.m 2>/dev/null)
if [ -n "$bad" ]; then
  echo "tigercheck: these calls don't exist for NSString on 10.4 (use NBLongLong):"
  echo "$bad"
  exit 1
fi
