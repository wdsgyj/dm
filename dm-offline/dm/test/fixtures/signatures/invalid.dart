int named(int value, {int extra = 0}) => value + extra;

T generic<T>(T value) => value;

class Example {
  int instance(int value) => value;
}

int identity(int value) => value;

int optional([int value = 5]) => value;

List<int> unsupported() => [1, 2];
