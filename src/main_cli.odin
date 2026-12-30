package main

import "core:os"
import cli "./cli"

main :: proc() {
	args: []string
	if len(os.args) > 1 {
		args = os.args[1:]
	}
	code := cli.run_cli(args, os.to_writer(os.stdout), os.to_writer(os.stderr))
	free_all(context.temp_allocator)
	os.exit(code)
}
