# 3rdparty/argparse

> Copyright (c) 2012-2013 Yecheng Fu <cofyc.jackson@gmail.com>

The files within this directory are from the [argparse](https://github.com/cofyc/argparse) project.
Their [license](https://github.com/cofyc/argparse/blob/master/LICENSE) hereby grants any person to redistribute and/or modify this software under the terms of the MIT license.

## Local changes

This copy differs from upstream. Among the differences:

- `struct argparse` has an `error_hint` field. When it is set, it is printed
  after a parse error that exits, and an unknown option prints no usage text.
- An integer option given an empty value is refused with "expects an integer
  value"; float options are as upstream.
- An integer option given a value that does not fit in an `int` is refused with
  "numerical result out of range".
- A yes/no option given a value (`--name=value`, `--no-name=value`, the value
  empty or not) is refused with "takes no value".
