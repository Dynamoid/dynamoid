# frozen_string_literal: true

module Dynamoid
  module Transactions
    class Mutation
      # @private
      module Builders
        class PutRequestBuilder
          def initialize(model_class, item)
            @model_class = model_class
            @item = item
          end

          def request
            # Require primary key not to exist yet so existing items are never overwritten.
            expression_attribute_names = { '#_h' => @model_class.hash_key }
            condition = 'attribute_not_exists(#_h)'

            if @model_class.range_key?
              expression_attribute_names['#_r'] = @model_class.range_key
              condition += ' AND attribute_not_exists(#_r)'
            end

            {
              put: {
                item: @item,
                table_name: @model_class.table_name,
                condition_expression: condition,
                expression_attribute_names: expression_attribute_names
              }
            }
          end
        end
      end
    end
  end
end
