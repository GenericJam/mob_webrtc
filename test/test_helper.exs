# :host_native tests need the ex_dtls / ex_libsrtp NIFs built for this machine:
#   mix test --include host_native
ExUnit.start(exclude: [:host_native])
