Code.require_file("support/control_server_helper.exs", __DIR__)
Code.require_file("support/fake_transport_helper.exs", __DIR__)
Code.require_file("support/conformance_server_helper.exs", __DIR__)

exclude = if System.get_env("REXEX_LIVE") == "1", do: [], else: [:live]
exclude = if :os.type() == {:unix, :linux}, do: exclude, else: [:linux_downloads | exclude]
ExUnit.start(exclude: exclude, assert_receive_timeout: 1_000)
