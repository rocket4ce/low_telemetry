# Tests tagged :s3 need a real S3-compatible bucket (see docker-compose.test.yml).
exclude = if System.get_env("LT_TEST_S3_HOST"), do: [], else: [:s3]

ExUnit.start(exclude: exclude)
