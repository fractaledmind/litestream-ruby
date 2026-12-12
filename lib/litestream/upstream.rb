module Litestream
  module Upstream
    VERSION = "0.5.20"

    # rubygems platform name => upstream release filename
    NATIVE_PLATFORMS = {
      "aarch64-linux" => "litestream-#{VERSION}-linux-arm64.tar.gz",
      "arm64-darwin" => "litestream-#{VERSION}-darwin-arm64.tar.gz",
      "arm64-linux" => "litestream-#{VERSION}-linux-arm64.tar.gz",
      "x86_64-darwin" => "litestream-#{VERSION}-darwin-x86_64.tar.gz",
      "x86_64-linux" => "litestream-#{VERSION}-linux-x86_64.tar.gz"
    }

    CHECKSUMS = {
      "litestream-0.5.20-linux-x86_64.tar.gz" => "4e1688865b0b3e064de9ca3c6b4145389c4835b05c416e584f034b9c3bf424f6",
      "litestream-0.5.20-linux-arm64.tar.gz" => "3d6161620c67fbaa040e17a3cc829216199ecb6b0e0773d77ea93b0c75230328",
      "litestream-0.5.20-darwin-x86_64.tar.gz" => "6c52979a1eed0c3273f6ebecb1a61a69c4d5d334b2ad17f750e5b00d1f927b9c",
      "litestream-0.5.20-darwin-arm64.tar.gz" => "9427b9027d4e6bd144685d94e739445f5899000e333dc3c894c9f30edf0d16ce"
    }

    def self.download_url(filename)
      "https://github.com/benbjohnson/litestream/releases/download/v#{VERSION}/#{filename}"
    end
  end
end
