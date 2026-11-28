# Host tests for native code that has no platform dependencies.
#
#     make -C test/native run
CFLAGS = -std=gnu11 -Wall -Wextra -Werror -O2

TESTS = playout_test

run: $(TESTS)
	@for t in $(TESTS); do ./$$t || exit 1; done

playout_test: playout_test.c ../../priv/native/audio/mob_webrtc_playout.h
	$(CC) $(CFLAGS) playout_test.c -o $@

clean:
	rm -f $(TESTS)

.PHONY: run clean
