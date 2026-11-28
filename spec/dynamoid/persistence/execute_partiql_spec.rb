# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Dynamoid::Persistence do
  describe '.execute_partiql' do
    let(:klass) do
      new_class(class_name: 'Document') do
        field :name
        field :age, :integer
      end
    end

    it 'executes an INSERT statement and returns nil' do
      klass.create_table

      result = klass.execute_partiql(
        "INSERT INTO \"#{klass.table_name}\" VALUE { 'id': '1', 'name': 'Alice', 'age': 30 }"
      )

      expect(result).to be_nil
      loaded = klass.find('1')
      expect(loaded.name).to eql('Alice')
      expect(loaded.age).to eql(30)
    end

    it 'executes an UPDATE statement and returns nil' do
      obj = klass.create!(name: 'Alice', age: 30)

      result = klass.execute_partiql(
        "UPDATE \"#{klass.table_name}\" SET name = 'Bob' WHERE id = '#{obj.id}'"
      )

      expect(result).to be_nil
      expect(obj.reload.name).to eql('Bob')
    end

    it 'executes a DELETE statement and returns nil' do
      obj = klass.create!(name: 'Alice', age: 30)

      result = klass.execute_partiql(
        "DELETE FROM \"#{klass.table_name}\" WHERE id = '#{obj.id}'"
      )

      expect(result).to be_nil
      expect(klass.exists?(obj.id)).to be(false)
    end

    it 'accepts bind parameters as an array' do
      obj = klass.create!(name: 'Alice', age: 30)

      klass.execute_partiql(
        "UPDATE \"#{klass.table_name}\" SET name = ?, age = ? WHERE id = ?",
        ['Bob', 35, obj.id]
      )

      reloaded = obj.reload
      expect(reloaded.name).to eql('Bob')
      expect(reloaded.age).to eql(35)
    end

    it 'returns nil when WHERE condition evaluates to false' do
      obj = klass.create!(name: 'Alice', age: 30)

      result = klass.execute_partiql(
        "UPDATE \"#{klass.table_name}\" SET name = ? WHERE id = ? AND age = ?",
        ['Bob', obj.id, 99]
      )

      expect(result).to be_nil
      expect(obj.reload.name).to eql('Alice')
    end
  end
end
