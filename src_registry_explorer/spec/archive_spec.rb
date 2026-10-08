require 'rubygems/package'
require 'stringio'
require_relative '../backend/runtime'

RSpec.describe RegistryExplorer::ArchiveReader do
  around do |example|
    Dir.mktmpdir('registry-archives-') do |root|
      @root, @runtime = root, runtime(root)
      begin
        example.run
      ensure
        @runtime.stop
      end
    end
  end

  def archive(name: 'folder/file.txt', contents: 'text', gzip: false)
    buffer = StringIO.new(''.b)
    Gem::Package::TarWriter.new(buffer) do |tar|
      tar.mkdir('folder', 0o755)
      tar.add_file_simple(name, 0o644, contents.bytesize) { |file| file.write(contents) }
      tar.add_symlink('link', '/etc/passwd', 0o777)
    end
    bytes = buffer.string
    if gzip
      compressed = StringIO.new(''.b)
      Zlib::GzipWriter.wrap(compressed) { |writer| writer.write(bytes) }
      bytes = compressed.string
    end
    blob(@root, bytes)
  end

  it 'lists plain and gzip tar files without extracting them' do
    [false, true].each do |gzip|
      sha = archive(gzip: gzip)
      tree = @runtime.archives.structure(sha)
      expect(tree[:size]).to eq(4)
      expect(tree['folder']['file.txt'][:size]).to eq(4)
      expect(@runtime.archives.content(sha, 'folder/file.txt')).to eq('text')
      expect(@runtime.archives.content(sha, 'link')).to eq('File not found')
      expect(Dir.children(@root)).to contain_exactly('blobs', '.registry-explorer.lock')
    end
  end

  it 'handles empty members and rejects traversal in requests and headers' do
    sha = archive(contents: '')
    expect(@runtime.archives.content(sha, 'folder/file.txt')).to eq('')
    expect { @runtime.archives.content(sha, '../etc/passwd') }.to raise_error(RegistryExplorer::InvalidInput)
    unsafe = archive(name: '../outside')
    expect { @runtime.archives.structure(unsafe) }.to raise_error(RegistryExplorer::InvalidInput)
  end

  it 'bounds previews and reports invalid compression' do
    sha = archive(contents: 'x' * (RegistryExplorer::ArchiveReader::MAX_MEMBER_BYTES + 1))
    expect { @runtime.archives.content(sha, 'folder/file.txt') }.to raise_error(RegistryExplorer::InvalidInput)
    invalid = blob(@root, "\x1f\x8bgarbage".b)
    expect { @runtime.archives.structure(invalid) }.to raise_error(RegistryExplorer::InvalidInput)
  end

  it 'uses the last duplicate member, matching tar extraction without double-counting sizes' do
    buffer = StringIO.new(''.b)
    Gem::Package::TarWriter.new(buffer) do |tar|
      tar.add_file_simple('file.txt', 0o644, 3) { |file| file.write('old') }
      tar.add_file_simple('file.txt', 0o644, 5) { |file| file.write('newer') }
    end
    sha = blob(@root, buffer.string)
    expect(@runtime.archives.content(sha, 'file.txt')).to eq('newer')
    expect(@runtime.archives.structure(sha)[:size]).to eq(5)
    expect(@runtime.archives.content(sha, 'file.txt')).to eq('newer')
  end
end
