from qgis.core import QgsProject
import processing

# Settings
TYPE_FIELD = 'type'   # name of the field holding the type value
SOURCE_LAYER = 'ota_muu_maanpeite_kasin_piirretty'

jobs = [
    {
        'type_value': '5',
        'other_layer': 'ota_paallystetty_taydennetty_dissolved',
        'output_name': 'ota_paallystetty_edited_01',
    },
    {
        'type_value': '6',
        'other_layer': 'ota_paallystamaton_taydennetty_dissolved',
        'output_name': 'ota_paallystamaton_edited_01',
    },
]


def get_layer(name):
    layers = QgsProject.instance().mapLayersByName(name)
    if not layers:
        raise Exception(f"Layer '{name}' not found in the project")
    return layers[0]


source = get_layer(SOURCE_LAYER)

for job in jobs:
    other = get_layer(job['other_layer'])

    # 1. Extract features of the given type from the source layer
    extracted = processing.run('native:extractbyattribute', {
        'INPUT': source,
        'FIELD': TYPE_FIELD,
        'OPERATOR': 0,  # =
        'VALUE': job['type_value'],
        'OUTPUT': 'memory:'
    })['OUTPUT']

    # 2. Merge the extracted features with the other layer
    merged = processing.run('native:mergevectorlayers', {
        'LAYERS': [extracted, other],
        'CRS': other.crs(),
        'OUTPUT': 'memory:'
    })['OUTPUT']

    # 3. Dissolve everything into one (multipart) feature
    result = processing.run('native:dissolve', {
        'INPUT': merged,
        'FIELD': [],
        'OUTPUT': 'memory:'
    })['OUTPUT']

    result.setName(job['output_name'])
    QgsProject.instance().addMapLayer(result)
    print(f"{job['output_name']}: {result.featureCount()} features")